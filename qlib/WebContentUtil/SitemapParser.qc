# -*- mode: qore; indent-tabs-mode: nil -*-

/*  SitemapParser.qc Copyright 2026 Qore Technologies, s.r.o.

    Permission is hereby granted, free of charge, to any person obtaining a
    copy of this software and associated documentation files (the "Software"),
    to deal in the Software without restriction, including without limitation
    the rights to use, copy, modify, merge, publish, distribute, sublicense,
    and/or sell copies of the Software, and to permit persons to whom the
    Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
    FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
    DEALINGS IN THE SOFTWARE.
*/

#! Main namespace
public namespace WebContentUtil {

#! Parses sitemap.xml and sitemap-index.xml files per the sitemaps.org protocol
/** Implements the <a href="https://www.sitemaps.org/protocol.html">sitemaps.org protocol</a>
    for both regular sitemap files (containing \c &lt;urlset&gt;&lt;url&gt;&lt;loc&gt;) and sitemap
    index files (containing \c &lt;sitemapindex&gt;&lt;sitemap&gt;&lt;loc&gt;).  Uses libxml2 (via
    @ref Qore::Xml::parse_xml() and the underlying @ref Qore::Xml::XmlDoc) for
    namespace-aware parsing — robust to whitespace, attribute ordering, and
    encoding declarations that the regex approach in older crawlers would miss.

    All methods are static.

    @par Example: parse a sitemap file
    @code{.py}
list<string> urls = SitemapParser::parseUrls(sitemap_xml);
    @endcode

    @par Example: fetch and recursively parse with index support
    @code{.py}
list<string> urls = SitemapParser::fetchAndParse("https://example.com/", {
    "user_agent": "MyBot/1.0",
    "headers": {"Authorization": "Bearer token"},
    "max_depth": 3,
});
    @endcode

    @since %WebContentUtil 1.0
*/
public class SitemapParser {
    #! Default per-request HTTP timeout when fetching sitemap files
    const DefaultRequestTimeout = 30s;

    #! Maximum recursion depth for sitemap-index files referencing sub-sitemaps
    /** Spec doesn't impose a hard limit but real-world index trees are
        usually 1-2 deep.  Capping at 3 prevents infinite recursion from
        misconfigured or malicious sitemaps that loop back to themselves.
    */
    const DefaultMaxIndexDepth = 3;

    #! Maximum total URLs to extract from a single sitemap fetch
    /** Sitemaps can legally contain 50,000 URLs each, and an index can chain
        unboundedly.  We cap the total at 100k by default to bound memory and
        keep the crawler from getting wedged on a single sitemap.
    */
    const DefaultMaxUrls = 100000;

    #! The maximum size of a sitemap file in bytes, as in the protocol; a larger one is skipped
    const MaxResponseBytes = 52428800;

    #! Parse a sitemap or sitemap-index XML document and return all discovered URLs
    /** Detects whether the document is a regular sitemap (\c &lt;urlset&gt;) or an
        index (\c &lt;sitemapindex&gt;) by inspecting the root element.  For regular
        sitemaps the returned list contains the page URLs.  For index files
        the returned list contains the sub-sitemap URLs (the caller must fetch
        and recursively parse each one — use @ref fetchAndParse() for that).

        Both standard sitemap namespace declarations are accepted:
        \c http://www.sitemaps.org/schemas/sitemap/0.9 and the rare
        \c https:// variant; namespace prefix is also accepted (e.g.
        \c <sm:urlset xmlns:sm="...">).

        @param xml the sitemap XML body
        @return list of URLs (page URLs for sitemap files, sub-sitemap URLs
            for index files); empty if the document is malformed
    */
    static list<string> parseUrls(string xml) {
        XmlDoc doc;
        try {
            doc = new XmlDoc(xml);
        } catch (hash<ExceptionInfo> ex) {
            return ();
        }

        return SitemapParser::getUrls(doc);
    }

    #! Returns True if the parsed sitemap document is a sitemap-index
    /** A sitemap-index has \c &lt;sitemapindex&gt; as its root element and contains
        \c &lt;sitemap&gt;&lt;loc&gt; entries pointing to sub-sitemaps.  A regular sitemap
        has \c &lt;urlset&gt; as its root and contains \c &lt;url&gt;&lt;loc&gt; entries.

        @param xml the sitemap XML body
        @return True if the root element is \c &lt;sitemapindex&gt;, False otherwise
            (including parse failures)
    */
    static bool isIndex(string xml) {
        XmlDoc doc;
        try {
            doc = new XmlDoc(xml);
        } catch (hash<ExceptionInfo> ex) {
            return False;
        }
        return SitemapParser::isIndexDoc(doc);
    }

    #! Fetch a sitemap from a URL and recursively parse sitemap-index entries
    /** Issues an HTTP GET against \a sitemap_url, parses the response with
        @ref parseUrls(), and if the document is a sitemap-index recursively
        fetches each referenced sub-sitemap up to \c max_index_depth levels.

        Total returned URLs are capped at \c max_urls to bound memory.

        @param sitemap_url the URL of the sitemap or sitemap-index to fetch
        @param opts options hash:
          - \c user_agent (\c *string): User-Agent header
          - \c headers (\c *hash<string, string>): extra HTTP headers (auth, etc.), sent only to the origin of
            \c origin_url
          - \c origin_url (\c *string): a URL of the origin that \c headers are for; default: \a sitemap_url
          - \c allowed_origins (\c *softlist&lt;string&gt;): URLs of further origins that a redirect
            or an entry of a sitemap index can lead to; those of the same site as \a sitemap_url are always allowed
            (see @ref WebFetcher::isSameSite())
          - \c before_request (\c *code<nothing(string)>): called with the URL before each request; an exception
            ends the reading of further sitemaps
          - \c before_entry (\c *code<nothing()>): called before each entry of a sitemap index is looked at, also if no
            request is sent for it; an exception ends the reading of further sitemaps
          - \c error_callback (\c *code<nothing(string, hash<ExceptionInfo>)>): called with the URL of each sitemap that
            cannot be read.  Entries of a sitemap index for which no request is sent, for example because of their
            origin or depth, are reported together, with the URL of the index and their number, once for each kind of
            error
          - \c allow_private (bool, default @ref True): allow private and internal targets
          - \c blocked_hostnames (\c *list&lt;string&gt;): hostnames to reject
          - \c request_timeout (\c *timeout): per-request HTTP timeout
          - \c max_index_depth (int, default 3): maximum sitemap-index recursion depth
          - \c max_urls (int, default 100000): hard cap on returned URL count, and on the number of entries of all
            sitemap indexes together that are looked at (\c SITEMAP-LIMIT-ERROR)
          - \c max_url_length (\c *int): longer URLs, in bytes, are neither returned nor read, and \c error_callback is
            called with \c SITEMAP-URL-LENGTH-ERROR once for each sitemap that has some; no limit by default
          - \c long_url_filter (\c *code<bool(string)>): called with each longer URL of a page; those for which it
            returns @ref False are not reported.  Longer entries of a sitemap index that have another origin never are

        @return list of page URLs discovered; a sitemap that cannot be read is skipped
    */
    static list<string> fetchAndParse(string sitemap_url, *hash<auto> opts) {
        int max_depth = opts.max_index_depth ?? DefaultMaxIndexDepth;
        int max_urls = opts.max_urls ?? DefaultMaxUrls;
        timeout request_timeout = opts.request_timeout ?? DefaultRequestTimeout;
        string user_agent = opts.user_agent ?? "Qore-WebContentUtil-Sitemap/1.0";
        *hash<string, string> extra_headers = opts.headers;

        *code<nothing(string)> before_request = opts.before_request;
        *code<nothing(string, hash<ExceptionInfo>)> error_callback = opts.error_callback;
        SitemapReader reader({
            "user_agent": user_agent,
            "headers": extra_headers,
            "origin_url": opts.origin_url ?? sitemap_url,
            "max_depth": max_depth,
            "max_urls": max_urls,
            "max_url_length": opts.max_url_length,
            "long_url_filter": opts.long_url_filter,
            "before_entry": opts.before_entry,
        }, (sitemap_url,) + (opts.allowed_origins ?? ()), error_callback);
        reader.fetcher = new WebFetcher({
            "allow_private": opts.allow_private ?? True,
            "blocked_hostnames": opts.blocked_hostnames,
            "connect_timeout": 5s,
            "request_timeout": request_timeout,
            "max_response_bytes": MaxResponseBytes,
            "before_request": sub (string url) {
                on_error reader.stop = True;
                if (before_request) {
                    before_request(url);
                }
                ++reader.num_requests;
            },
        });
        # the fetcher refers to the reader
        on_exit remove reader.fetcher;
        reader.read(sitemap_url, 0);
        return reader.urls;
    }

    #! Internal: returns the URLs of a sitemap or a sitemap index
    static list<string> getUrls(XmlDoc doc) {
        # Use a namespace-agnostic XPath that matches both <loc> in
        # <urlset><url> and in <sitemapindex><sitemap>.  local-name()
        # ignores any namespace prefix the document might use.
        list<string> urls = ();
        list<auto> loc_nodes = doc.evalXPath(
            "//*[local-name()='loc']");
        foreach auto node in (loc_nodes) {
            string text = trim(node.getContent());
            if (text.val() && text =~ /^https?:\/\//i) {
                urls += text;
            }
        }
        return urls;
    }

    #! Internal: returns True if the document is a sitemap index
    static bool isIndexDoc(XmlDoc doc) {
        return doc.evalXPath("//*[local-name()='sitemapindex']") ? True : False;
    }
}

#! Internal: reads a sitemap and the sitemaps that it names
class SitemapReader {
    public {
        WebFetcher fetcher;
        #! the URLs found
        list<string> urls = ();
        #! set when no more requests can be sent
        bool stop = False;
        #! the number of requests sent
        int num_requests = 0;
    }

    private {
        hash<auto> opts;
        list<string> origins;
        *code<nothing(string, hash<ExceptionInfo>)> error_callback;
        # Avoid revisits when an index file points back at itself or
        # cross-references already-seen sub-sitemaps
        hash<string, bool> visited = {};
        # the number of entries of sitemap indexes that were looked at
        int num_entries = 0;
        # if it was reported that there are more
        bool limit_reported = False;
        # the errors of the origins whose host was refused: the address of such a host is not looked up again
        hash<string, hash<ExceptionInfo>> refused_origins = {};
    }

    constructor(hash<auto> opts, list<string> origins, *code<nothing(string, hash<ExceptionInfo>)> error_callback) {
        self.opts = opts;
        self.origins = origins;
        self.error_callback = error_callback;
    }

    #! reads a sitemap; an error is reported and ends only the reading of this one
    /** @return the error, if it is an entry of a sitemap index for which no request was sent: it is not reported, as an
        index can have any number of them
    */
    *hash<ExceptionInfo> read(string url, int depth) {
        # a URL with a NUL character, such as a Sitemap line of a robots.txt file, is invalid and cannot be a key
        if (url.contains(chr(0)) || visited{url}) {
            return NOTHING;
        }
        visited{url} = True;
        int requests = num_requests;
        list<hash<ExceptionInfo>> errors = ();
        try {
            readIntern(url, depth, \errors);
        } catch (hash<ExceptionInfo> ex) {
            if (depth && !stop && num_requests == requests) {
                remove visited{url};
                # these errors are those of the host, not of the rest of the URL
                if (ex.err =~ /^SSRF-BLOCKED/ || ex.err == "WEB-FETCH-DNS-ERROR") {
                    refused_origins{WebFetcher::getOrigin(url)} = ex;
                }
                return ex;
            }
            errors += ex;
        }
        if (error_callback) {
            map error_callback(url, $1), errors;
        }
        return NOTHING;
    }

    private static hash<ExceptionInfo> getError(string err, string desc) {
        try {
            throw err, desc;
        } catch (hash<ExceptionInfo> ex) {
            return ex;
        }
    }

    #! returns the error for an entry of an index that is known to be refused without a request, if any
    private *string getKnownRefusal(string url, int depth) {
        if (depth > opts.max_depth) {
            return "SITEMAP-DEPTH-ERROR";
        }
        if (!accept(url)) {
            return "SITEMAP-ORIGIN-ERROR";
        }
        return refused_origins{WebFetcher::getOrigin(url)}.err;
    }

    private bool accept(string url) {
        try {
            return WebFetcher::hasOrigin(url, origins) || WebFetcher::isSameSite(origins[0], url);
        } catch (hash<ExceptionInfo> ex) {
            # not a valid URL
            return False;
        }
    }

    private readIntern(string url, int depth, reference<list<hash<ExceptionInfo>>> errors) {
        if (depth > opts.max_depth) {
            throw "SITEMAP-DEPTH-ERROR", sprintf("sitemap %y is not read, as it is more than %d levels below the first "
                "one", SsrfFilter::maskUrl(url), opts.max_depth);
        }
        if (depth && !accept(url)) {
            throw "SITEMAP-ORIGIN-ERROR", sprintf("sitemap %y is not read, as it has another origin",
                SsrfFilter::maskUrl(url));
        }
        hash<auto> resp = fetcher.get(url, {
            "User-Agent": opts.user_agent,
            "Accept": "application/xml, text/xml, */*",
        }, opts.headers, opts.origin_url, \accept());
        if (resp.status_code != 200) {
            throw "SITEMAP-HTTP-STATUS-ERROR", sprintf("HTTP %d received fetching sitemap %y", resp.status_code,
                SsrfFilter::maskUrl(url));
        }

        XmlDoc doc(resp.body.typeCode() == NT_BINARY ? resp.body.toString("UTF-8") : string(resp.body ?? ""));
        list<string> found = SitemapParser::getUrls(doc);
        bool index = SitemapParser::isIndexDoc(doc);
        delete doc;
        int long_urls = 0;
        # the first error and the number of the entries that were refused, by error code; the entries after the first
        # one with the same error are only counted
        hash<string, hash<auto>> refused = {};
        foreach string entry in (found) {
            if (stop || urls.size() >= opts.max_urls) {
                break;
            }
            if (index && opts.before_entry) {
                on_error stop = True;
                opts.before_entry();
            }
            if (index && ++num_entries > opts.max_urls) {
                if (!limit_reported) {
                    limit_reported = True;
                    errors += SitemapReader::getError("SITEMAP-LIMIT-ERROR", sprintf("sitemap %y is not read to its "
                        "end, as the sitemap indexes have more than %d entries", SsrfFilter::maskUrl(url), opts.max_urls));
                }
                break;
            }
            if (exists opts.max_url_length && entry.size() > opts.max_url_length) {
                if (index ? accept(entry) : (!opts.long_url_filter || opts.long_url_filter(entry))) {
                    ++long_urls;
                }
                continue;
            }
            # Index file: recurse into sub-sitemaps; regular file: collect URLs
            if (index) {
                if (!visited{entry}) {
                    *string err = getKnownRefusal(entry, depth + 1);
                    if (err && refused{err}) {
                        ++refused{err}.count;
                        continue;
                    }
                }
                if (*hash<ExceptionInfo> ex = read(entry, depth + 1)) {
                    if (!refused{ex.err}) {
                        refused{ex.err} = {"ex": ex, "count": 0};
                    }
                    ++refused{ex.err}.count;
                }
            } else {
                urls += entry;
            }
        }
        foreach hash<auto> i in (refused.pairIterator()) {
            errors += SitemapReader::getError(i.key, sprintf("%d entr%s of sitemap %y %s not read; the first error: %s",
                i.value.count, i.value.count == 1 ? "y" : "ies", SsrfFilter::maskUrl(url),
                i.value.count == 1 ? "is" : "are", i.value.ex.desc));
        }
        if (long_urls) {
            errors += SitemapReader::getError("SITEMAP-URL-LENGTH-ERROR", sprintf("%d URL%s of sitemap %y %s longer than %d "
                "bytes and not used",
                long_urls, long_urls == 1 ? "" : "s", SsrfFilter::maskUrl(url), long_urls == 1 ? "is" : "are",
                opts.max_url_length));
        }
    }
}

} # namespace WebContentUtil
