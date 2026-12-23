# -*- mode: qore; indent-tabs-mode: nil -*-

/*  WebFetcher.qc Copyright 2026 Qore Technologies, s.r.o.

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

#! HTTP client for GET requests that checks the target of each request, also of each redirect
/** Used by @ref WebContentUtil::WebCrawler "WebCrawler", @ref WebContentUtil::RobotsTxt "RobotsTxt" and
    @ref WebContentUtil::SitemapParser "SitemapParser".

    - Redirects are followed here, up to @ref MaxRedirects, and not by the HTTP client: each target is checked with
      the rules of @ref WebContentUtil::SsrfFilter "SsrfFilter" before a request is sent to it.
    - An \c http connection is made to the address that was checked. An \c https connection is made to the host name,
      whose addresses are checked before each request, and the certificate of the server is verified for the name,
      whatever the TLS verification mode of the process. If no address has to be checked (\c allow_private without
      a blocked address and without \c dns_pin), the TLS verification mode of the process applies.
    - The host of a URL must be a plain hostname or an IP address (see
      @ref WebContentUtil::SsrfFilter::isValidHost() "SsrfFilter::isValidHost()").
    - The headers of the caller and cookies are sent only to the origin (scheme, host and port) that they are meant
      for, and no longer once a redirect has left it. User information in a URL is never sent. As an \c http
      connection is made to an address, a cookie with a \c Domain attribute is not kept there.

    @par Example
    @code{.py}
WebFetcher fetcher({"blocked_hostnames": ("intranet.example.com",)});
hash<auto> resp = fetcher.get("https://example.com/", {"User-Agent": "MyBot/1.0"});
printf("%d from %s\n", resp.status_code, resp.final_url);
    @endcode

    @since %WebContentUtil 1.2
*/
public class WebFetcher {
    #! The maximum number of redirects that a request follows
    const MaxRedirects = 5;

    #! The status codes of a redirect that is followed
    const RedirectCodes = {
        301: True,
        302: True,
        303: True,
        307: True,
        308: True,
    };

    private {
        HttpClientIo::HttpClientConnectionManager mgr;
        #! the options of the check of a host
        hash<auto> check_opts;
        #! if the addresses of a host are checked, and not only its name
        bool check_addresses;
        #! called before each request
        *code<nothing(string)> before_request;
        #! if the address of a host is kept for the lifetime of the object
        bool dns_pin;
        #! guards \c pins and \c cookie_jars
        Mutex pin_mutex();
        hash<string, string> pins = {};
        #! the cookies of each origin: several hosts can have the same address
        hash<string, HttpClientIo::CookieJar> cookie_jars = {};
    }

    #! Creates the object
    /** @param opts options:
          - \c allow_private (bool, default @ref False): allow private and internal targets
          - \c blocked_hostnames (\c *list&lt;string&gt;): additional hostnames to reject
          - \c dns_pin (bool, default @ref False): keep the checked address of a host for further \c http requests
          - \c connect_timeout (timeout, default 10s)
          - \c request_timeout (timeout, default 30s): for each request of a redirect chain
          - \c max_response_bytes (\c *int): the maximum size of the body of a response; a larger one is not read to its
            end and raises \c HTTP-CLIENT-RESPONSE-BODY-TOO-LARGE
          - \c before_request (\c *code<nothing(string)>): called with the URL before each request, also of a
            redirect; an exception ends the request. A request that has been sent is not interrupted: it can take up to
            \c connect_timeout and \c request_timeout
    */
    constructor(*hash<auto> opts) {
        check_opts = {
            "allow_private": opts.allow_private ?? False,
            "blocked_hostnames": opts.blocked_hostnames,
        };
        dns_pin = opts.dns_pin ?? False;
        before_request = opts.before_request;
        check_addresses = dns_pin || !check_opts.allow_private
            || (select check_opts.blocked_hostnames, ip_address_type($1) != "invalid");
        hash<HttpClientIo::HttpClientConnectionManagerOptions> mgr_opts({
            "connect_timeout": opts.connect_timeout ?? 10s,
            "request_timeout": opts.request_timeout ?? 30s,
            "redirect_passthru": True,
        });
        if (exists opts.max_response_bytes) {
            # 0 would be no limit
            mgr_opts.max_response_body_size = max(1, opts.max_response_bytes);
        }
        if (check_addresses) {
            mgr_opts.ssl_verify_mode = SSL_VERIFY_PEER;
        }
        mgr = new HttpClientIo::HttpClientConnectionManager(mgr_opts);
    }

    #! Sends a GET request and follows redirects
    /** @param url an \c http or \c https URL; user information is ignored
        @param headers headers that are sent with each request
        @param origin_headers headers, such as credentials, that are sent only to the origin of \a origin_url; they
        replace \a headers of the same name
        @param origin_url a URL of the origin that \a origin_headers are for; the default is \a url
        @param accept_redirect called with the target of each redirect; the redirect is refused if it returns
        @ref False

        @return the response of the HTTP client with \c final_url: the URL of the response, without user information
        or fragment, and \c redirect_codes: the list of the status codes of the redirects that were followed

        @throw SSRF-BLOCKED the URL or the target of a redirect has a private or internal address
        @throw SSRF-BLOCKED-HOSTNAME the URL or the target of a redirect has a blocked hostname or address
        @throw WEB-FETCH-URL-ERROR the URL or the target of a redirect is not a valid \c http or \c https URL
        @throw WEB-FETCH-DNS-ERROR the host has no address that can be checked
        @throw HTTP-CLIENT-RESPONSE-BODY-TOO-LARGE the body of a response is larger than \c max_response_bytes
        @throw WEB-FETCH-REDIRECT-ERROR a redirect has no valid location, was refused, leads back to an earlier URL, or
        is one too many
    */
    hash<auto> get(string url, *hash<auto> headers, *hash<auto> origin_headers, *string origin_url,
            *code<bool(string)> accept_redirect) {
        hash<auto> target = WebFetcher::parseTarget(url);
        # set to False when a redirect leaves the origin; a redirect back to it does not get the headers again
        bool in_origin = !exists origin_url || WebFetcher::getOrigin(origin_url) == target.origin;
        string home = target.origin;
        hash<string, bool> seen = {};
        list<int> redirect_codes = ();
        while (True) {
            seen{target.url} = True;
            *string address = checkTarget(target);
            if (before_request) {
                before_request(target.url);
            }
            hash<auto> request_headers = headers ?? {};
            hash<HttpClientIo::HttpClientRequestOptions> request_opts({"cookies": in_origin});
            if (in_origin) {
                # the name of a header has no case
                hash<string, bool> names = map {$1.lwr(): True}, keys (origin_headers ?? {});
                request_headers = (map {$1.key: $1.value}, request_headers.pairIterator(), !names{$1.key.lwr()}) ?? {};
                request_headers += origin_headers ?? {};
                request_opts.cookie_jar = getCookieJar(target.origin);
            }
            string base_url = target.origin;
            if (address) {
                base_url = sprintf("http://%s:%d", WebFetcher::bracketHost(address), target.port);
                # a Host header of the caller is kept
                if (!(select keys request_headers, $1.lwr() == "host")) {
                    request_headers.Host = target.authority;
                }
            }
            hash<auto> resp = mgr.request(base_url, "GET", target.path, request_headers, NOTHING, NOTHING, True,
                request_opts);
            if (!RedirectCodes{resp.status_code}) {
                return resp + {"final_url": target.url, "redirect_codes": redirect_codes};
            }
            redirect_codes += resp.status_code;

            string from = SsrfFilter::maskUrl(target.url);
            if (seen.size() > MaxRedirects) {
                throw "WEB-FETCH-REDIRECT-ERROR", sprintf("more than %d redirects; the last one is from %y",
                    MaxRedirects, from);
            }
            auto location = resp.headers.location;
            if (location.typeCode() != NT_STRING || !location.val()) {
                throw "WEB-FETCH-REDIRECT-ERROR", sprintf("the redirect from %y does not have one location", from);
            }
            string next_url;
            try {
                next_url = resolve_url(target.url, location, RESOLVE_URL_ENCODE | RESOLVE_URL_NO_FRAGMENT);
            } catch (hash<ExceptionInfo> ex) {
                throw "WEB-FETCH-REDIRECT-ERROR", sprintf("the redirect from %y has an invalid location (%s)", from,
                    ex.err);
            }
            target = WebFetcher::parseTarget(next_url);
            if (target.origin != home) {
                in_origin = False;
            }
            if (seen{target.url}) {
                throw "WEB-FETCH-REDIRECT-ERROR", sprintf("the redirect from %y leads back to %y", from,
                    SsrfFilter::maskUrl(target.url));
            }
            if (accept_redirect && !accept_redirect(target.url)) {
                throw "WEB-FETCH-REDIRECT-ERROR", sprintf("the redirect from %y to %y is not accepted", from,
                    SsrfFilter::maskUrl(target.url));
            }
        }
    }

    #! Returns the origin of a URL: the scheme, the host, and the port if it is not the default port of the scheme
    /** The scheme and host are in lower case, so that the origins of two URLs can be compared as strings

        @param url an \c http or \c https URL

        @return the origin, such as \c "https://example.com" or \c "http://[::1]:8080"

        @throw WEB-FETCH-URL-ERROR not a valid \c http or \c https URL
    */
    static string getOrigin(string url) {
        return WebFetcher::parseTarget(url).origin;
    }

    #! Returns True if a URL has one of the given origins
    /** @param url the URL to check
        @param origins URLs of the origins

        @return True if the URL is a valid \c http or \c https URL and has the origin of one of \a origins
    */
    static bool hasOrigin(string url, softlist<string> origins) {
        try {
            string origin = WebFetcher::getOrigin(url);
            return (select origins, WebFetcher::getOrigin($1) == origin) ? True : False;
        } catch (hash<ExceptionInfo> ex) {
            return False;
        }
    }

    #! Returns True if two URLs are of the same site
    /** That is, the host is the same or differs only in the prefix \c "www.", and the scheme is the same or changes
        from \c http to \c https.  The ports are the same, or those of the schemes.

        @throw WEB-FETCH-URL-ERROR not a valid \c http or \c https URL
    */
    static bool isSameSite(string from, string to) {
        hash<auto> f = WebFetcher::parseTarget(from);
        hash<auto> t = WebFetcher::parseTarget(to);
        return (f.protocol == t.protocol || t.protocol == "https")
            && (f.port == t.port || (f.port == 80 && f.protocol == "http" && t.port == 443 && t.protocol == "https"))
            && (f.host == t.host || f.host == "www." + t.host || "www." + f.host == t.host);
    }

    #! Returns a host for a URL: an IPv6 address in brackets, any other host as it is
    static string bracketHost(string host) {
        return host.contains(":") ? "[" + host + "]" : host;
    }

    #! Parses the URL of a request
    /** @return a hash with the keys \c protocol, \c host, \c port, \c authority, \c origin, \c path (with the
        query) and \c url

        @throw WEB-FETCH-URL-ERROR not a valid \c http or \c https URL
    */
    private static hash<auto> parseTarget(string url) {
        hash<auto> parts;
        try {
            parts = parse_url(url);
        } catch (hash<ExceptionInfo> ex) {
            throw "WEB-FETCH-URL-ERROR", sprintf("URL %y cannot be parsed: %s", SsrfFilter::maskUrl(url), ex.err);
        }
        string protocol = (parts.protocol ?? "https").lwr();
        if ((protocol != "http" && protocol != "https") || !parts.host.val()) {
            throw "WEB-FETCH-URL-ERROR", sprintf("URL %y is not an http or https URL with a host",
                SsrfFilter::maskUrl(url));
        }
        if (!SsrfFilter::isValidHost(parts.host)) {
            throw "WEB-FETCH-URL-ERROR", sprintf("URL %y has an invalid host", SsrfFilter::maskUrl(url));
        }
        string host = parts.host.lwr();
        int default_port = protocol == "https" ? 443 : 80;
        int port = parts.port ?? default_port;
        string authority = WebFetcher::bracketHost(host);
        if (port != default_port) {
            authority += sprintf(":%d", port);
        }
        string path = regex_subst(parts.path ?? "/", "#.*$", "", RE_DotAll);
        if (!path.startsWith("/")) {
            path = "/" + path;
        }
        string origin = protocol + "://" + authority;
        # the URL has exactly these parts
        hash<auto> check;
        try {
            check = parse_url(origin + path);
        } catch (hash<ExceptionInfo> ex) {
            throw "WEB-FETCH-URL-ERROR", sprintf("URL %y cannot be parsed: %s", SsrfFilter::maskUrl(url), ex.err);
        }
        if (check.protocol != protocol || check.host != host || (check.port ?? default_port) != port
                || check.username || check.password) {
            throw "WEB-FETCH-URL-ERROR", sprintf("URL %y is ambiguous", SsrfFilter::maskUrl(url));
        }
        return {
            "protocol": protocol,
            "host": host,
            "port": port,
            "authority": authority,
            "origin": origin,
            "path": path,
            "url": origin + path,
        };
    }

    #! Checks the target of a request
    /** @return the address to connect to; @ref nothing if the connection is made to the host of the URL

        @throw SSRF-BLOCKED the target has a private or internal address
        @throw SSRF-BLOCKED-HOSTNAME the target has a blocked hostname or address
        @throw WEB-FETCH-DNS-ERROR the host has no address that can be checked
    */
    private *string checkTarget(hash<auto> target) {
        SsrfFilter::checkHost(target.url, target.host, check_opts);
        if (!check_addresses || ip_address_type(target.host) != "invalid") {
            return NOTHING;
        }
        bool http = target.protocol == "http";
        if (dns_pin && http) {
            AutoLock al(pin_mutex);
            if (*string address = pins{target.host}) {
                return address;
            }
        }
        # a host without an address is refused: the HTTP client would look it up again and could get another answer
        list<string> addresses;
        try {
            addresses = resolveHost(target.host);
        } catch (hash<ExceptionInfo> ex) {
            throw "WEB-FETCH-DNS-ERROR", sprintf("the host of URL %y cannot be resolved: %s: %s",
                SsrfFilter::maskUrl(target.url), ex.err, ex.desc);
        }
        if (!addresses) {
            throw "WEB-FETCH-DNS-ERROR", sprintf("the host of URL %y has no address",
                SsrfFilter::maskUrl(target.url));
        }
        map SsrfFilter::checkAddress(target.url, $1, check_opts), addresses;
        if (!http) {
            return NOTHING;
        }
        string address = (select addresses, ip_address_type($1) == "IPv4")[0] ?? addresses[0];
        if (dns_pin) {
            AutoLock al(pin_mutex);
            pins{target.host} = address;
        }
        return address;
    }

    #! Returns the cookies of an origin
    private HttpClientIo::CookieJar getCookieJar(string origin) {
        AutoLock al(pin_mutex);
        if (!cookie_jars{origin}) {
            cookie_jars{origin} = new HttpClientIo::CookieJar();
        }
        return cookie_jars{origin};
    }

    #! Returns the addresses of a host
    private list<string> resolveHost(string host) {
        return cast<list<string>>(map $1.address, getaddrinfo(host, NOTHING, AF_UNSPEC, AI_ADDRCONFIG),
            $1.address.val());
    }
}

} # namespace WebContentUtil
