# -*- mode: qore; indent-tabs-mode: nil -*-

/*  WebCrawler.qc Copyright 2026 Qore Technologies, s.r.o.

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

#! Internal: the cancellation of a crawl
class CrawlCancellation {
    private {
        *code<bool()> cancel_check;
        bool canceled = False;
    }

    constructor(*code<bool()> cancel_check) {
        self.cancel_check = cancel_check;
    }

    #! returns True if the crawl can be canceled
    bool hasCheck() {
        return exists cancel_check;
    }

    #! returns True if the crawl is canceled; the caller's code is not asked for a new decision after it has returned True
    bool isCanceled() {
        if (!canceled && cancel_check && cancel_check()) {
            canceled = True;
        }
        return canceled;
    }

    #! called before each request
    /** @throw WEBCRAWLER-CANCELED the crawl is canceled
    */
    check(*string url) {
        if (isCanceled()) {
            throw "WEBCRAWLER-CANCELED", "the crawl was canceled";
        }
    }
}

#! Parallel BFS web crawler
/** Crawls a website starting from a seed URL using breadth-first traversal with
    parallel HTTP requests via @ref HttpClientIo::HttpClientConnectionManager. Features:

    - HTTP/2 and HTTP/3 multiplexing for high throughput (both protocols supported on a
      single connection); automatic protocol auto-selection via Alt-Svc discovery upgrades
      from HTTP/2 to HTTP/3 when available
    - HTTP/1.1 fallback with multiple connections per host
    - Redirect following with a check of each target (see @ref WebContentUtil::WebFetcher "WebFetcher")
    - Automatic rate limiting detection and throttling on 429/503 responses
    - URL normalization and deduplication
    - SSRF protection (default-deny private/internal addresses)
    - robots.txt compliance (RFC 9309)
    - URL extension and link scheme blacklists
    - Configurable depth, page cap, concurrency, and delay
    - Progress reporting via callback
    - Pluggable thread launcher (\c start_thread option) — required when imported into a
      context where @ref Qore::PO_NO_THREAD_CONTROL is set, such as Qorus services

    @par Example
    @code{.py}
list<hash<auto>> pages = WebCrawler::crawl("https://docs.example.com/", {
    "max_depth": 3,
    "max_pages": 500,
    "concurrency": 10,
    "delay_ms": 50,
    "user_agent": "MyBot/1.0",
    "progress": sub (int pages, int queued) {
        stderr.printf("  crawled %d pages, %d queued\n", pages, queued);
    },
});
    @endcode

    @since %WebContentUtil 1.0
*/
public class WebCrawler {
    #! Default maximum crawl depth
    const DefaultMaxDepth = 3;

    #! Default maximum pages to crawl
    const DefaultMaxPages = 500;

    #! The default cap on requests sent is this many times max_pages
    const DefaultAttemptsFactor = 4;

    #! The default cap on requests sent is at least this number
    const MinDefaultAttempts = 20;

    #! Default number of concurrent requests per batch
    const DefaultConcurrency = 10;

    #! Default connect timeout
    const DefaultConnectTimeout = 10s;

    #! Default request timeout
    const DefaultRequestTimeout = 30s;

    #! Minimum text length to keep a page (characters)
    const MinTextLength = 50;

    #! The maximum number of URLs that are kept in addition to the queue
    const MaxLinksLeft = 200000;

    #! The maximum size in bytes of the URLs that are kept in addition to the queue, and of those of one page
    const MaxLinksLeftSize = 32 * 1024 * 1024;

    #! The maximum length of a URL in bytes: longer ones are reported and not requested
    const MaxUrlLength = 2048;

    #! Slice size for cancellable sleeps — bounds the worst-case latency
    #! between a cancel_check returning True and the crawler observing it
    const CancelSlice = 250ms;

    #! Default User-Agent header sent for crawl requests
    /** Generic Qore-library identifier.  Higher-level callers (\c qctl, \c saasctl,
        \c QorusAiWebCrawler) should override this with their own User-Agent.
    */
    const DefaultUserAgent = "Qore-WebContentUtil/1.0 (+https://qore.org)";

    #! Default maximum response body size in bytes (10 MiB)
    /** Pages larger than this are skipped — likely binary content the
        \c text/html content-type filter missed, or a DoS attempt.
    */
    const DefaultMaxResponseBytes = 10485760;

    #! Default URL extensions to skip pre-fetch (binary/non-HTML content)
    /** Applied as a suffix-on-path filter during link extraction so we don't
        waste a HTTP round trip on links that are clearly not crawlable HTML.
    */
    const DefaultSkipExtensions = (
        "pdf", "zip", "tar", "gz", "tgz", "bz2", "rar", "7z",
        "png", "jpg", "jpeg", "gif", "ico", "svg", "webp", "bmp",
        "mp3", "mp4", "mov", "avi", "wmv", "ogg", "wav", "webm",
        "css", "js", "json", "xml", "rss", "atom",
        "woff", "woff2", "ttf", "eot", "otf",
        "exe", "dmg", "msi", "deb", "rpm", "iso",
    );

    #! URL schemes that are NEVER followed during link extraction
    /** These are link-extraction artifacts (mail/phone/javascript) or local-resource
        schemes that should never be crawled.
    */
    const BlockedLinkSchemes = (
        "javascript:", "mailto:", "tel:", "sms:", "data:",
        "vbscript:", "file:", "chrome:", "about:", "ftp:", "ftps:",
    );

    #! URL schemes the crawler can fetch
    /** The crawler is an HTTP client: it fetches with
        @ref WebContentUtil::WebFetcher "WebFetcher"
        and discovers further URLs from HTML responses.  A seed using any other
        scheme cannot be crawled at all — see @ref checkCrawlableScheme().
    */
    const CrawlableSchemes = {
        "http": True,
        "https": True,
    };

    private {
        # Configuration (set in constructor)
        int max_depth;
        int max_pages;
        # Upper bound on the requests the crawl sends, whatever their outcome.  max_pages bounds only the pages that
        # were fetched and committed, so a site whose links all fail (404, 5xx, a connection error, a non-HTML file)
        # would otherwise be fetched once per link it advertises, however many that is.
        int max_attempts;
        int concurrency;
        int delay_ms;
        bool allow_private_ips;
        *list<string> blocked_hostnames;
        hash<string, bool> skip_ext_set;
        string user_agent;
        int max_response_bytes;
        int min_text_length;
        bool respect_robots;
        *code<nothing(int, int)> progress;
        *code<bool(string)> url_filter;
        #! Optional thread launcher — required under PO_NO_THREAD_CONTROL
        *code<int(code<nothing()>)> start_thread;
        #! Optional cancellation hook — polled between batches, before each
        #! request and inside rate-limit / crawl-delay sleeps; when it returns
        #! True the run exits gracefully and returns whatever pages were
        #! collected so far
        CrawlCancellation cancellation;
        #! Optional pre-fetch filter — called with each URL just before the
        #! HTTP request; return False to skip the fetch entirely (no body,
        #! no link extraction, no page recorded).  Use cases: external
        #! denylists, cache-based dedup against a trusted cached link graph,
        #! per-tenant URL policies that change between crawls
        *code<bool(string)> should_fetch_callback;
        #! Optional post-fetch hook — called after a page is successfully
        #! fetched, with the rich page hash (url, title, content, raw_body,
        #! response_headers, depth).  The callback can perform side effects
        #! (DB persistence, ingestion enqueue, hash-based change detection)
        #! and return either a modified page hash to include in the pages
        #! list, or @ref nothing to skip accumulation entirely (streaming /
        #! memory-pressure mode).  Link extraction proceeds regardless.
        *code<*hash<auto>(hash<auto>)> page_callback;
        #! Optional error callback — called when a page fetch fails with
        #! the URL and exception info.  Without this, fetch errors are silent.
        *code<nothing(string, hash<ExceptionInfo>)> error_callback;

        # Derived configuration
        # the origin and path that the crawled pages are below; guarded by state_mutex once the crawl runs, as the
        # redirect of the seed can change it
        hash<auto> scope;
        # the seed; the caller's headers are sent only to its origin
        string seed;
        # further origins of robots.txt files and sitemaps
        list<string> allowed_origins;
        # if sitemaps are read
        bool use_sitemap;
        # the sitemap of the caller; otherwise that of the origin of the scope is read
        *string sitemap_url;
        # the robots.txt files by origin; one that does not exist is an empty one
        hash<string, RobotsTxt> robots = {};
        # the origins whose robots.txt file is being read by a thread
        hash<string, Counter> robots_loading = {};

        # HTTP client
        WebFetcher fetcher;

        # Caller-supplied extra headers (auth tokens, custom User-Agent
        # overrides, X-Forwarded-For for testing, etc.) merged into every
        # request after the built-in headers so callers can override
        # anything except the User-Agent default
        *hash<string, string> extra_headers;

        # Shared crawl state — guarded by state_mutex
        Mutex state_mutex();
        hash<string, bool> visited = {};
        list<hash<auto>> queue = ();
        list<hash<auto>> pages = ();
        # Count of pages actually fetched and committed.  This is what the
        # max_pages cap is enforced against — NOT pages.size(), because callers
        # using streaming mode return NOTHING from page_callback (so nothing is
        # appended to `pages`) yet every fetch must still count toward the cap.
        # In non-streaming mode num_fetched == pages.size(), so behaviour is
        # unchanged for callers that accumulate results.
        int num_fetched = 0;
        # Requests sent so far, guarded by state_mutex: also those of redirects, repeated requests, robots.txt files
        # and sitemaps
        int num_attempts = 0;
        # the lists of URLs that were not looked at to their end, as there were as many URLs in the queue as requests are
        # left: hashes with "urls", "pos", "depth", "scope" and
        # "size", the size of the URLs from "pos" in bytes
        list<hash<auto>> links_left = ();
        # the number of URLs in links_left
        int num_links_left = 0;
        # their size in bytes
        int size_links_left = 0;
        # the limits of num_links_left and size_links_left; the second one is also the limit for the links of a page
        int max_links_left = MaxLinksLeft;
        int max_links_left_size = MaxLinksLeftSize;
        # if URLs were dropped, as links_left was full or as a page had too many
        bool links_dropped = False;
        # the errors of sitemaps that were reported: a sitemap can be read twice
        hash<string, bool> sitemap_errors = {};

        # Per-batch state (reset each batch)
        int rate_limited;
        Counter cnt;

        # Sleep helper — Condition::wait(Mutex, timeout) is permitted under
        # PO_NO_PROCESS_CONTROL while usleep()/sleep() are not, so we use a
        # private mutex+condition for inter-batch and crawl-delay sleeps that
        # works in Qorus service contexts.
        Mutex sleep_mutex();
        Condition sleep_cond();
    }

    #! Internal helper: sleep for the given duration without using usleep()
    /** Uses Condition::wait() on a private mutex/condition pair so the call is
        classified as thread-control rather than process-control, allowing it
        to run under PO_NO_PROCESS_CONTROL (e.g. inside Qorus user services).

        When a \c cancel_check callback was supplied to the constructor, the
        sleep is broken into short slices (250 ms) and the cancel callback is
        polled between slices.  This bounds the worst-case latency between a
        cancel request and the crawler returning to ~250 ms regardless of the
        configured rate-limit / crawl-delay value.

        @param duration the requested sleep duration
        @return True if the sleep completed normally, False if it was
            interrupted by a cancel_check returning True
    */
    private bool sleepDuration(date duration) {
        if (!cancellation.hasCheck()) {
            sleep_mutex.lock();
            on_exit sleep_mutex.unlock();
            sleep_cond.wait(sleep_mutex, duration);
            return True;
        }
        # Cancellable sleep: break into CancelSlice slices and poll
        # cancel_check between slices.
        date remaining = duration;
        while (remaining > 0s) {
            if (cancellation.isCanceled()) {
                return False;
            }
            date wait_dur = remaining < CancelSlice ? remaining : CancelSlice;
            {
                sleep_mutex.lock();
                on_exit sleep_mutex.unlock();
                sleep_cond.wait(sleep_mutex, wait_dur);
            }
            remaining -= wait_dur;
        }
        return !cancellation.isCanceled();
    }

    #! Construct a crawler from a seed URL and an options hash
    /** See @ref crawl() for the option documentation.

        @param seed_url the starting URL
        @param opts crawl options
        @throw WEBCRAWLER-UNSUPPORTED-SCHEME if the seed URL is not an
            @ref CrawlableSchemes "http:// or https:// URL"
        @throw SSRF-BLOCKED if the seed URL targets a private/internal address
            and \c allow_private_ips is not True
        @throw WEBCRAWLER-ROBOTS-ERROR if \c respect_robots is True and the robots.txt file of the seed is unreachable
        @throw WEBCRAWLER-OPTION-ERROR an element of \c page_domains is not a domain
        @throw WEBCRAWLER-URL-LENGTH-ERROR the seed URL is longer than @ref MaxUrlLength
    */
    constructor(string seed_url, *hash<auto> opts) {
        if (seed_url.size() > MaxUrlLength) {
            throw "WEBCRAWLER-URL-LENGTH-ERROR", sprintf("the seed URL has %d bytes; the maximum is %d",
                seed_url.size(), MaxUrlLength);
        }
        max_depth = opts.max_depth ?? DefaultMaxDepth;
        max_pages = opts.max_pages ?? DefaultMaxPages;
        max_attempts = opts.max_attempts ?? max(max_pages * DefaultAttemptsFactor, MinDefaultAttempts);
        concurrency = opts.concurrency ?? DefaultConcurrency;
        delay_ms = opts.delay_ms ?? 0;
        progress = opts.progress;
        url_filter = opts.url_filter;

        # Phase A options
        allow_private_ips = opts.allow_private_ips ?? False;
        blocked_hostnames = opts.blocked_hostnames;
        allowed_origins = cast<list<string>>(map WebFetcher::getOrigin($1), opts.allowed_origins ?? ());
        list<string> skip_extensions = opts.skip_extensions ?? DefaultSkipExtensions;
        foreach string ext in (skip_extensions) {
            skip_ext_set{ext.lwr()} = True;
        }

        # Phase C options
        user_agent = opts.user_agent ?? DefaultUserAgent;
        max_response_bytes = opts.max_response_bytes ?? DefaultMaxResponseBytes;
        min_text_length = opts.min_text_length ?? MinTextLength;
        respect_robots = opts.respect_robots ?? True;

        # Optional thread launcher (required under PO_NO_THREAD_CONTROL)
        start_thread = opts.start_thread;

        # Caller-supplied extra HTTP headers
        extra_headers = opts.headers;

        # Caller-supplied cancellation hook
        cancellation = new CrawlCancellation(opts.cancel_check);

        # Caller-supplied pre-fetch filter
        should_fetch_callback = opts.should_fetch_callback;

        # Caller-supplied post-fetch hook
        page_callback = opts.page_callback;

        # Caller-supplied error callback
        error_callback = opts.error_callback;

        # Sitemap pre-seeding (Phase 5 feature 5)
        use_sitemap = opts.use_sitemap ?? False;
        sitemap_url = opts.sitemap_url;

        # DNS pinning (Phase 5 feature 6)
        bool dns_pin = opts.dns_pin ?? False;

        # Reject a seed the crawler could never fetch before validating the
        # target: otherwise the failure surfaces from the SSRF check, which
        # reports what is wrong with the target rather than with the scheme
        WebCrawler::checkCrawlableScheme(seed_url);

        # Validate seed URL — throws SSRF-BLOCKED if private and not allowed
        SsrfFilter::checkUrl(seed_url, {
            "allow_private": allow_private_ips,
            "blocked_hostnames": blocked_hostnames,
        });

        seed = seed_url;

        scope = WebCrawler::getScope(seed_url) + {"domains": WebCrawler::getDomains(opts.page_domains)};

        # Phase C: fetch robots.txt for the seed origin
        if (respect_robots) {
            try {
                requireRobots(seed_url);
            } catch (hash<ExceptionInfo> ex) {
                # run() returns no page if the crawl was canceled
                if (ex.err != "WEBCRAWLER-CANCELED") {
                    rethrow;
                }
            }
        }

        # Seed the crawl atomically
        string seed_norm = UrlNormalizer::normalize(seed_url);
        visited{seed_norm} = True;
        queue += {"url": seed_norm, "depth": 0, "is_seed": True};

        # HTTP client
        fetcher = new WebFetcher({
            "allow_private": allow_private_ips,
            "blocked_hostnames": blocked_hostnames,
            "dns_pin": dns_pin,
            "connect_timeout": DefaultConnectTimeout,
            "request_timeout": DefaultRequestTimeout,
            "max_response_bytes": max_response_bytes,
            # the crawler is not referred to, as it holds the fetcher
            "before_request": \cancellation.check(),
        });

        # Pre-seed the queue from sitemap.xml if requested.  Sitemap URLs
        # are subject to the same scope/dedup/SSRF filters as URLs
        # discovered through link extraction during the BFS — see the
        # filter chain in fetchOne() at the link-claim step.
        if (use_sitemap) {
            seedFromSitemap();
        }
    }

    #! Internal: returns the domains of the \c page_domains option in the form in which hosts are compared
    private static list<string> getDomains(*softlist<string> domains) {
        list<string> rv = ();
        foreach string domain in (domains ?? ()) {
            if (!SsrfFilter::isValidHost(domain) || domain.startsWith(".")) {
                throw "WEBCRAWLER-OPTION-ERROR", sprintf("%y in \"page_domains\" is not a domain", domain);
            }
            rv += SsrfFilter::normalizeHost(domain);
        }
        return rv;
    }

    #! Internal: counts a request
    /** @param limit the number of requests that can be sent

        @throw WEBCRAWLER-LIMIT-ERROR the limit is reached
    */
    private countRequest(int limit) {
        AutoLock al(state_mutex);
        if (num_attempts >= limit) {
            throw "WEBCRAWLER-LIMIT-ERROR", sprintf("the crawl has sent %d requests; \"max_attempts\" is %d",
                num_attempts, max_attempts);
        }
        ++num_attempts;
    }

    #! Internal: pre-seed the queue with URLs discovered from a sitemap.xml
    /** Fetches the sitemap via @ref SitemapParser::fetchAndParse(), normalizes
        each URL, and adds those that pass the same filter chain the BFS link
        extractor uses (scope, dedup against \c visited, scheme/extension
        filters, url_filter, robots.txt, SSRF).  Failures are logged silently — sitemap
        seeding is best-effort and the crawl falls back to BFS-only.

        Sitemaps can use half of the requests of the crawl, so that some are left for pages.
    */
    private seedFromSitemap() {
        string url = sitemap_url ?? scope.origin + "/sitemap.xml";
        list<string> sitemap_urls;
        int next_check = clock_getmillis();
        try {
            sitemap_urls = SitemapParser::fetchAndParse(url, {
                "user_agent": user_agent,
                "headers": extra_headers,
                "origin_url": seed,
                "allowed_origins": (scope.origin,) + allowed_origins,
                "allow_private": allow_private_ips,
                "blocked_hostnames": blocked_hostnames,
                "max_url_length": MaxUrlLength,
                "long_url_filter": bool sub (string long_url) {
                    return isLongUrlWanted(long_url, getScope());
                },
                "before_request": sub (string request_url) {
                    cancellation.check();
                    countRequest(max_attempts / 2);
                },
                "before_entry": sub () {
                    # the caller's code is not called for every entry
                    if (cancellation.hasCheck() && clock_getmillis() >= next_check) {
                        cancellation.check();
                        next_check = clock_getmillis() + CancelSlice.durationMilliseconds();
                    }
                },
                "error_callback": sub (string error_url, hash<ExceptionInfo> ex) {
                    reportSitemapError(url, error_url, ex);
                },
            });
        } catch (hash<ExceptionInfo> ex) {
            return;
        }
        queueUrls(sitemap_urls, 0, getScope());
    }

    private hash<auto> getScope() {
        AutoLock al(state_mutex);
        return scope;
    }

    #! Internal: returns True if a URL would be requested if it were not too long
    /** The \c robots.txt file and the address of the host are not checked
    */
    private bool isLongUrlWanted(string url, hash<auto> url_scope) {
        *string normalized = WebCrawler::getUrlInScope(url, url_scope);
        try {
            return normalized && !WebCrawler::hasBlockedExtension(normalized, skip_ext_set)
                && (!url_filter || url_filter(normalized));
        } catch (hash<ExceptionInfo> ex) {
            # an error of the caller's code does not end the processing of the other links
            return False;
        }
    }

    #! Internal: reports a sitemap that was not read, once
    /** @param main_url the first sitemap; if the caller has not named it, a site without one (status 404 or 410) is not
        an error
        @param url the sitemap URL that failed to load
        @param ex the exception raised while reading that sitemap
    */
    private reportSitemapError(string main_url, string url, hash<ExceptionInfo> ex) {
        if (!error_callback || ex.err == "WEBCRAWLER-CANCELED"
                || (!sitemap_url && url == main_url && ex.err == "SITEMAP-HTTP-STATUS-ERROR" && ex.desc =~ /^HTTP (404|410) /)) {
            return;
        }
        {
            AutoLock al(state_mutex);
            string key = ex.err + " " + url;
            if (sitemap_errors{key}) {
                return;
            }
            sitemap_errors{key} = True;
        }
        try {
            error_callback(url, ex);
        } catch (hash<ExceptionInfo> ex1) {
            # an error of the caller's code is no error of a sitemap, and does not end the reading of the others
        }
    }

    #! Internal: reports links of a page that are not requested, as they are too long
    private reportLongUrls(string url, int count) {
        if (!count || !error_callback) {
            return;
        }
        try {
            throw "WEBCRAWLER-URL-LENGTH-ERROR", sprintf("%d link%s of the page %s longer than %d bytes and not "
                "requested", count, count == 1 ? "" : "s", count == 1 ? "is" : "are", MaxUrlLength);
        } catch (hash<ExceptionInfo> ex) {
            try {
                error_callback(url, ex);
            } catch (hash<ExceptionInfo> ex1) {
                # an error of the caller's code does not end the processing of the other links
            }
        }
    }

    #! Internal: adds the URLs of a page or a sitemap to the queue, as long as requests are left for them
    /** The rest is kept for fillQueue(), as a queued URL does not need a request if \c should_fetch_callback or a
        \c robots.txt file refuses it.  It must not be called with \c state_mutex held, as the filters call code of the
        caller and look up addresses.
    */
    private queueUrls(list<string> urls, int depth, hash<auto> url_scope) {
        hash<auto> links = {"urls": urls, "pos": 0, "depth": depth, "scope": url_scope,
            "size": (foldl $1 + $2, (map $1.size(), urls)) ?? 0};
        {
            AutoLock al(state_mutex);
            if (links_left) {
                # the URLs found first are requested first
                keepLinks(links, False);
                return;
            }
        }
        queueLinks(links, False);
    }

    #! Internal: queues URLs that were left, if the queue is empty; called while no page is fetched
    /** After the call, \c links_left is empty, or its first URL is one that would be requested if a request were left
    */
    private fillQueue() {
        while (True) {
            hash<auto> links;
            {
                AutoLock al(state_mutex);
                if (queue || !links_left || num_fetched >= max_pages) {
                    return;
                }
                links = shift links_left;
                num_links_left -= links.urls.size() - links.pos;
                size_links_left -= links.size;
            }
            if (!queueLinks(links, True)) {
                return;
            }
        }
    }

    #! Internal: keeps URLs for fillQueue(); called with \c state_mutex held
    /** If there is no room for all of them, the first ones are kept
    */
    private keepLinks(hash<auto> links, bool first) {
        int num = links.urls.size() - links.pos;
        if (!first && (num_links_left + num > max_links_left
                || size_links_left + links.size > max_links_left_size)) {
            links_dropped = True;
            int max_num = min(num, max_links_left - num_links_left);
            int max_size = max_links_left_size - size_links_left;
            int size = 0;
            for (num = 0; num < max_num; ++num) {
                int url_size = links.urls[links.pos + num].size();
                if (size + url_size > max_size) {
                    break;
                }
                size += url_size;
            }
            if (!num) {
                return;
            }
            links += {"urls": links.urls[links.pos..(links.pos + num - 1)], "pos": 0, "size": size};
        }
        num_links_left += num;
        size_links_left += links.size;
        if (first) {
            unshift links_left, links;
        } else {
            push links_left, links;
        }
    }

    #! Internal: queues the URLs of a page or a sitemap from the given position
    /** @return False if URLs are left or the crawl is canceled
    */
    private bool queueLinks(hash<auto> links, bool first) {
        # the hosts whose address was checked; it is checked again before each request
        hash<string, bool> hosts = {};
        int next_check = clock_getmillis();
        list<string> urls = links.urls;
        for (int i = links.pos, int e = urls.size(); i < e; ++i) {
            # the caller's code is not called for every URL
            if (cancellation.hasCheck() && clock_getmillis() >= next_check) {
                if (cancellation.isCanceled()) {
                    return False;
                }
                next_check = clock_getmillis() + CancelSlice.durationMilliseconds();
            }
            # the size of the URLs after this one
            int rest = links.size - urls[i].size();
            *string normalized = WebCrawler::getUrlInScope(urls[i], links.scope);
            if (!normalized || isVisited(normalized) || !acceptUrl(normalized, \hosts)) {
                links.size = rest;
                continue;
            }
            AutoLock al(state_mutex);
            if (visited{normalized}) {
                links.size = rest;
                continue;
            }
            if (num_attempts + queue.size() >= max_attempts) {
                links.pos = i;
                keepLinks(links, first);
                return False;
            }
            links.size = rest;
            visited{normalized} = True;
            queue += {"url": normalized, "depth": links.depth};
        }
        return True;
    }

    private bool isVisited(string url) {
        AutoLock al(state_mutex);
        return visited{url} ?? False;
    }

    #! Internal: returns the robots.txt file of the origin of a URL
    /** The file is read by the first thread that needs it; it must not hold \c state_mutex.
    */
    private RobotsTxt getRobots(string url) {
        string origin = WebFetcher::getOrigin(url);
        while (True) {
            *Counter other;
            {
                AutoLock al(state_mutex);
                if (*RobotsTxt known = robots{origin}) {
                    return known;
                }
                other = robots_loading{origin};
                if (!other) {
                    robots_loading{origin} = new Counter(1);
                }
            }
            if (other) {
                other.waitForZero();
                continue;
            }
            on_exit {
                AutoLock al(state_mutex);
                Counter done = remove robots_loading{origin};
                done.dec();
            }
            RobotsTxt loaded = readRobots(origin) ?? new RobotsTxt("", user_agent);
            {
                AutoLock al(state_mutex);
                robots{origin} = loaded;
                # the target of a redirect to another site does not delay the crawl
                if (origin == scope.origin || WebCrawler::inDomains(origin, scope.domains ?? ())) {
                    setCrawlDelay(loaded);
                }
            }
            return loaded;
        }
    }

    #! Internal: applies the delay of a robots.txt file; called with \c state_mutex held
    private setCrawlDelay(RobotsTxt file) {
        *int rdelay = file.getCrawlDelay();
        if (rdelay && rdelay * 1000 > delay_ms) {
            delay_ms = rdelay * 1000;
        }
    }

    #! Internal: reads the robots.txt file of an origin
    private *RobotsTxt readRobots(string origin) {
        return RobotsTxt::fetch(origin, user_agent, NOTHING, extra_headers, {
            "origin_url": seed,
            "allow_private": allow_private_ips,
            "blocked_hostnames": blocked_hostnames,
            "before_request": sub (string request_url) {
                cancellation.check();
                countRequest(max_attempts);
            },
        });
    }

    #! Internal: reads the robots.txt file of the origin of the scope
    /** @throw WEBCRAWLER-ROBOTS-ERROR the file is unreachable, so that nothing can be crawled
        @throw WEBCRAWLER-CANCELED the crawl is canceled
    */
    private requireRobots(string url) {
        if (*string error = getRobots(url).getError()) {
            cancellation.check();
            throw "WEBCRAWLER-ROBOTS-ERROR", sprintf("the site is not crawled, as %y cannot be read: %s",
                WebFetcher::getOrigin(url) + "/robots.txt", error);
        }
    }

    #! Internal: returns True if robots.txt allows a URL
    /** @throw WEBCRAWLER-ROBOTS-ERROR the file is unreachable
    */
    private bool isAllowedByRobots(string url) {
        if (!respect_robots) {
            return True;
        }
        requireRobots(url);
        return getRobots(url).isAllowed(parse_url(url).path ?? "/");
    }

    #! Internal: returns the scope of a crawl that starts at a URL
    /** The scope is the origin of the URL and everything below its path; the last segment of a path with a file
        extension is the name of a page and not part of it, unless a slash follows it.

        @param url the URL

        @return a hash with the keys \c origin and \c path; the path does not end with a slash
    */
    private static hash<auto> getScope(string url) {
        bool directory = WebCrawler::getPath(UrlNormalizer::normalize(url, {"preserve_trailing_slash": True}))
            .endsWith("/");
        url = UrlNormalizer::normalize(url);
        string path = WebCrawler::getPath(url);
        if (!directory && path =~ /\.[a-z]+$/i) {
            path = regex_subst(path, "/[^/]*$", "");
        }
        return {"origin": WebFetcher::getOrigin(url), "path": path == "/" ? "" : path};
    }

    #! Internal: returns the path of a normalized URL without its query
    private static string getPath(string url) {
        return regex_subst(parse_url(url).path ?? "/", "[?#].*$", "", RE_DotAll);
    }

    #! Internal: returns True if a normalized URL is in a scope
    private static bool inScope(string url, hash<auto> scope) {
        if (url !~ /^https?:\/\//) {
            return False;
        }
        string path = WebCrawler::getPath(url);
        return (WebFetcher::getOrigin(url) == scope.origin
                && (path == scope.path || path.startsWith(scope.path + "/"))
                && (scope.path == "" || !WebCrawler::hasHiddenParent(path)))
            || WebCrawler::inDomains(url, scope.domains ?? ());
    }

    #! Internal: returns True if a server can read a ".." segment in a normalized path
    /** That is, one next to an encoded slash, to a backslash, or before path parameters
    */
    private static bool hasHiddenParent(string path) {
        path = regex_subst(path, "%2[fF]|%5[cC]|\\\\", "/", RE_Global);
        return path =~ /\/\.\.(;|\/|$)/;
    }

    #! Internal: returns True if the host of a URL is one of the domains or a sub-domain, and the port is the default
    private static bool inDomains(string url, list<string> domains) {
        if (!domains) {
            return False;
        }
        # an origin has no default port
        hash<auto> parts = parse_url(WebFetcher::getOrigin(url));
        if (exists parts.port) {
            return False;
        }
        string host = SsrfFilter::normalizeHost(parts.host);
        bool is_ip = ip_address_type(host) != "invalid";
        return (select domains, host == $1 || (!is_ip && host.endsWith("." + $1))) ? True : False;
    }

    #! Internal: returns the normalized form of a URL; @ref nothing if it is invalid or not in the scope
    /** An invalid URL of a page or a sitemap does not end the processing of the others
    */
    private static *string getUrlInScope(string url, hash<auto> scope) {
        try {
            string normalized = UrlNormalizer::normalize(url);
            return WebCrawler::inScope(normalized, scope) ? normalized : NOTHING;
        } catch (hash<ExceptionInfo> ex) {
            return NOTHING;
        }
    }

    #! Internal: returns True if a URL that a page or a sitemap names can be crawled
    /** Must not be called with \c state_mutex held.

        Filters in order:
        -# URL extension blacklist (Phase A)
        -# caller-supplied url_filter
        -# robots.txt Disallow (Phase C), if the file of the origin was read; otherwise it is read and checked before
           the request
        -# SSRF check (Phase A) — DNS-resolved

        Cheap filters first; SSRF is last because it's a DNS lookup.

        @param url the normalized URL
        @param hosts the results of the last check by host
    */
    private bool acceptUrl(string url, reference<hash<string, bool>> hosts) {
        if (WebCrawler::hasBlockedExtension(url, skip_ext_set) || (url_filter && !url_filter(url))) {
            return False;
        }
        *RobotsTxt known;
        {
            AutoLock al(state_mutex);
            known = robots{WebFetcher::getOrigin(url)};
        }
        hash<auto> parts = parse_url(url);
        if (known && !known.isAllowed(parts.path ?? "/")) {
            return False;
        }
        if (hosts.hasKey(parts.host)) {
            return hosts{parts.host};
        }
        hosts{parts.host} = False;
        try {
            SsrfFilter::checkUrl(url, {
                "allow_private": allow_private_ips,
                "blocked_hostnames": blocked_hostnames,
            });
        } catch (hash<ExceptionInfo> ex) {
            return False;
        }
        hosts{parts.host} = True;
        return True;
    }

    #! Internal: returns True if the redirect of a page to a URL is followed
    /** The filters of the caller apply to the target as to the URL of a page, and the robots.txt file of its origin,
        also if it is not in the scope. The address of the target is checked by the fetcher.  The request is counted.

        @param url the target of the redirect
        @param is_seed if the page is the seed: \c url_filter is not asked if the target is of the same site
    */
    private bool acceptRedirect(string url, bool is_seed) {
        string normalized = UrlNormalizer::normalize(url);
        # the URLs of its links would be as long
        if (url.size() > MaxUrlLength) {
            return False;
        }
        bool same_site = is_seed && WebFetcher::isSameSite(seed, normalized);
        if ((!same_site && (WebCrawler::hasBlockedExtension(normalized, skip_ext_set)
                || (url_filter && !url_filter(normalized))))
                || (should_fetch_callback && !should_fetch_callback(normalized))) {
            return False;
        }
        if (!isAllowedByRobots(normalized)) {
            return False;
        }
        countRequest(max_attempts);
        return True;
    }

    #! Internal: moves the scope to another origin that the seed was redirected to
    /** The path of the scope is kept if the seed was redirected to a page below it, such as from
        \c "http://example.com/docs" to \c "https://www.example.com/docs/"; otherwise it is that of the target.

        The scope moves on the same site, and to any other target that \c url_filter accepted.
    */
    private moveScope(string url) {
        hash<auto> new_scope = scope + WebCrawler::getScope(url);
        if (new_scope.origin == scope.origin || (!url_filter && !WebFetcher::isSameSite(seed, url))) {
            return;
        }
        if (WebCrawler::inScope(UrlNormalizer::normalize(url), {"origin": new_scope.origin, "path": scope.path})) {
            new_scope.path = scope.path;
        }
        # it was read before the redirect was followed
        *RobotsTxt file = respect_robots ? getRobots(url) : NOTHING;
        {
            AutoLock al(state_mutex);
            scope = new_scope;
            if (file) {
                setCrawlDelay(file);
            }
        }
        # the URLs of the sitemap that were not in the scope before can be now
        if (use_sitemap) {
            seedFromSitemap();
        }
    }

    #! Run the crawl and return the collected pages
    /** Performs a breadth-first crawl from the seed URL passed to the constructor.
        Spawns parallel fetcher threads via the configured launcher (\c start_thread
        option, or @ref background under @ref Qore::PO_NO_THREAD_CONTROL).

        @return list of page hashes, each containing:
          - \c url (string): the page URL
          - \c title (string): the page title (from HTML &lt;title&gt; tag, or URL if none)
          - \c content (string): extracted plain text content
          - \c requested_url (string): only if the request was redirected to another page: the URL requested; \c url
            is the URL of the page that was received
          - \c redirect_codes (list of ints): only if the request was redirected: the status code of each redirect; the
            page has moved for good only if all are 301 or 308 (a redirect to a login page is usually a 302 or 303)
          - \c out_of_scope (bool): only if the page is not in the scope of the crawl: @ref True
    */
    list<hash<auto>> run() {
        while (True) {
            fillQueue();
            # Cancellation check at the top of every batch — gives the caller
            # a deterministic upper bound on how long after a cancel request
            # the crawl will keep running (one batch's fetches at most)
            if (cancellation.isCanceled()) {
                break;
            }
            # Drain a batch from the queue atomically
            list<hash<auto>> batch;
            int waiting = 0;
            bool left = False;
            {
                state_mutex.lock();
                on_exit state_mutex.unlock();
                if (num_fetched >= max_pages) {
                    break;
                }
                if (num_attempts >= max_attempts) {
                    waiting = queue.size();
                }
                left = waiting || (!queue && (links_left || links_dropped));
                while (!waiting && queue && batch.size() < concurrency) {
                    batch += shift queue;
                }
            }
            if (left && error_callback) {
                try {
                    if (!waiting && !links_left) {
                        throw "WEBCRAWLER-LIMIT-ERROR", "the crawl ends with URLs that were not requested, as its "
                            "pages have too many links";
                    }
                    throw "WEBCRAWLER-LIMIT-ERROR", sprintf("the crawl ends with URLs that were not requested (%d%s), as "
                        "it is limited to %d requests (\"max_attempts\")", waiting, links_left || links_dropped ? " or more" : "",
                        max_attempts);
                } catch (hash<ExceptionInfo> ex) {
                    error_callback(seed, ex);
                }
            }
            if (!batch) {
                break;
            }

            # Fetch all batch URLs in parallel
            rate_limited = 0;
            cnt = new Counter(batch.size());

            foreach hash<auto> item in (batch) {
                # Use the closure factory pattern to bind `item` at call time
                # rather than relying on closure capture-by-reference of the
                # foreach iteration variable.  Each makeFetchTask() invocation
                # creates a fresh activation record with its own `citem` parameter,
                # so each returned closure captures a different `citem`.
%ifdef PO_NO_THREAD_CONTROL
                # Under PO_NO_THREAD_CONTROL, the start_thread launcher is required
                if (!start_thread) {
                    cnt.dec();
                    throw "WEBCRAWLER-START-THREAD-REQUIRED",
                        "WebCrawler requires the 'start_thread' option when imported "
                        "into a context with PO_NO_THREAD_CONTROL set";
                }
                call_function(start_thread, makeFetchTask(item));
%else
                if (start_thread) {
                    call_function(start_thread, makeFetchTask(item));
                } else {
                    # background takes the call site argument by value, so item
                    # is bound at the call site (not lazily).  This is the same
                    # mechanism that makes makeFetchTask correct for start_thread.
                    background fetchOne(item);
                }
%endif
            }
            cnt.waitForZero();

            # Auto-throttle on rate limiting
            if (rate_limited > 0) {
                if (concurrency > 3) {
                    concurrency = concurrency / 2;
                }
                sleepDuration(2s);
            }

            if (progress) {
                int pcount;
                int qcount;
                {
                    state_mutex.lock();
                    on_exit state_mutex.unlock();
                    pcount = pages.size();
                    qcount = queue.size();
                }
                progress(pcount, qcount);
            }

            if (delay_ms > 0) {
                sleepDuration(delay_ms * 1ms);
            }
        }

        return pages;
    }

    #! Static factory: construct a WebCrawler and run it in one call
    /** This is the convenience entry point for callers that don't need an instance
        reference.  Equivalent to:
        @code{.py}
WebCrawler c(seed_url, opts);
return c.run();
        @endcode

        @param seed_url the starting URL
        @param opts crawl options hash:
          - \c max_depth (int, default 3): maximum link-follow depth
          - \c max_pages (int, default 500): hard page cap
          - \c max_attempts (int, default 4 * \c max_pages, at least 20): hard cap on the requests sent, whatever their
            outcome (a page, an error, an HTTP status other than 200, a file that is not HTML); redirects, requests
            that are sent again after a 429 or 503, \c robots.txt files and sitemaps count too, and sitemaps can use at
            most half of the requests.  If URLs are left when the crawl ends, also as a page has too many links,
            \c error_callback is called with \c WEBCRAWLER-LIMIT-ERROR.  URLs longer than 2048 bytes are never
            requested: \c error_callback is called once for each page that has such links in the scope of the crawl
            (\c WEBCRAWLER-URL-LENGTH-ERROR) and for each sitemap (\c SITEMAP-URL-LENGTH-ERROR)
          - \c page_domains (\c *softlist&lt;string&gt;): further domains whose pages are crawled: each stands for itself
            and its sub-domains, with \c http or \c https and the default port.  \c headers and cookies are never sent
            there, and the \c robots.txt file of each host is honored
          - \c concurrency (int, default 10): parallel requests per batch
          - \c delay_ms (int, default 0): delay between batches in milliseconds
          - \c progress (\c *code<nothing(int, int)>): progress callback (pages, queued)
          - \c url_filter (\c *code<bool(string)>): return True to accept a URL; called with the URLs of
            links and sitemaps and with the target of each redirect of a page, but for a redirect of the seed on the
            same site (see the note below).  It can be called in several threads at the same time
          - \c skip_extensions (\c *list&lt;string&gt;): URL extensions to skip pre-fetch
          - \c allow_private_ips (bool, default False): allow private/internal targets
          - \c blocked_hostnames (\c *list&lt;string&gt;): additional blocked hostnames
          - \c user_agent (\c *string): User-Agent header
          - \c max_response_bytes (int, default 10485760): skip pages larger than this; they are reported with
            \c error_callback, as their links are missing
          - \c min_text_length (int, default 50): drop pages whose extracted text is
            shorter than this many characters; set to 0 to keep every fetched page
            regardless of size (callers that store HTML and let downstream stages
            handle small content should pass 0)
          - \c respect_robots (bool, default True): honor robots.txt; as in RFC 9309, a file that does not exist (a 4xx
            status) allows everything, and a site whose file is unreachable is not crawled.  The file is read from
            the target of a redirect, also at another host.  The target of each redirect of a page is checked against
            the file of its own origin, also for the seed
          - \c headers (\c *hash<string, string>): extra HTTP request headers added
            to every request to the origin (scheme, host and port) of \a seed_url — typically auth
            credentials (\c Authorization, \c Cookie), session tokens, or custom \c X- headers;
            they are never sent to another origin
          - \c cancel_check (\c *code<bool()>): cancellation hook polled between
            batches, before each request, also of a redirect, and inside rate-limit / crawl-delay sleeps; return True to
            cause the run to exit gracefully and return whatever pages were
            collected so far.  A request that has been sent is not interrupted: it can take up to 10 seconds for the
            connection and 30 seconds for the response; otherwise the latency between cancel and return is
            ~250 ms regardless of \c delay_ms.  It can be called in several threads at the same time
          - \c should_fetch_callback (\c *code<bool(string)>): pre-fetch filter
            called with each URL just before the HTTP round trip; return False
            to skip the fetch entirely (no body, no link extraction, no page
            recorded); also called with the target of each redirect.  Use cases: external denylists, cache-based dedup,
            per-tenant URL policies that change between crawls.  Note that
            this is a *pre*-fetch hook; for *post*-fetch decisions (e.g.
            content-hash change detection where the body is needed) use
            \c page_callback instead
          - \c page_callback (\c *code<*hash&lt;auto&gt;(hash&lt;auto&gt;)>): post-fetch
            hook called with a rich page hash containing \c url, \c title,
            \c content, \c raw_body, \c response_headers, \c depth, and \c requested_url,
            \c redirect_codes and \c out_of_scope as in the result of @ref run().  Return
            either a (possibly modified) page hash to include in the result
            list, or @ref nothing to skip accumulation entirely (streaming /
            memory-pressure mode where the caller already persisted the page
            via side effect and doesn't need it kept in RAM).  Link extraction
            from the page proceeds regardless of the callback's return value.
            The callback is invoked outside the state mutex to avoid deadlocks
            when it acquires its own locks (e.g. DB transactions)
          - \c error_callback (\c *code<nothing(string, hash<ExceptionInfo>)>):
            called when a page fetch fails, with the URL and exception info; also for a page that is too large or is
            not HTML (\c WEBCRAWLER-CONTENT-TYPE-ERROR), and with \c use_sitemap for a sitemap that cannot be read,
            but for a \c /sitemap.xml that does not exist (status 404 or 410).
            Without this callback, fetch errors are silent (the URL is skipped)
          - \c use_sitemap (bool, default False): pre-seed the BFS queue from
            \c /sitemap.xml at the seed origin (or from \c sitemap_url if set).
            Sitemap-index files are recursively followed up to 3 levels deep.
            Discovered URLs are subject to the same scope/dedup/SSRF/robots.txt
            filters as URLs found via link extraction.  A sitemap that cannot be read is reported with
            \c error_callback, and the crawl goes on without it
          - \c sitemap_url (\c *string): explicit sitemap URL to use when
            \c use_sitemap is True; defaults to \c {seed_origin}/sitemap.xml
          - \c allowed_origins (\c *list&lt;string&gt;): URLs of further origins that
            sitemaps can be read from, by a redirect or an entry of a sitemap index; any other origin
            than those of the site of the seed (or of \c sitemap_url) is refused
          - \c dns_pin (bool, default False): keep the checked address of each host for
            the \c http requests of the rest of the crawl. Without it, the host is resolved
            and checked again for each request. In both cases an \c http connection is made
            to the address that was checked, unless \c allow_private_ips is set without
            \c dns_pin; an \c https connection is made to the host name, and the certificate
            of the server is verified for it (see @ref WebContentUtil::WebFetcher "WebFetcher")
          - \c start_thread (\c *code<int(code<nothing()>)>): thread launcher; REQUIRED
            when imported into a context with @ref Qore::PO_NO_THREAD_CONTROL set
        @return list of page hashes; see @ref run()

        @note
        - The scope of a crawl is the origin of the seed and everything below its path, and \c page_domains. Before
          %WebContentUtil 1.2, a seed without a path, such as \c "https://example.com", had every host in its scope;
          to crawl its sub-domains, set \c page_domains to \c "example.com". If the seed is redirected on
          the same site (from \c http to \c https, or with or without the prefix \c "www."), or to a target that
          \c url_filter accepts, the scope moves there. \c headers are still sent only to the origin of \a seed_url.
        - A redirect is followed, up to @ref WebContentUtil::WebFetcher::MaxRedirects "5" times, if each target
          passes the check of private addresses, \c blocked_hostnames, \c url_filter (not for the seed on the same
          site) and \c should_fetch_callback; a page of another host is reported with \c out_of_scope, and links to its
          own site are not followed. Any other redirect is reported with \c error_callback.

        @throw WEBCRAWLER-UNSUPPORTED-SCHEME if \a seed_url is not an
            @ref CrawlableSchemes "http:// or https:// URL"; local documentation
            belongs to @ref WebContentUtil::LocalDocReader "LocalDocReader"
        @throw SSRF-BLOCKED if \a seed_url targets a private/internal address
            and \c allow_private_ips is not True
        @throw WEBCRAWLER-ROBOTS-ERROR if \c respect_robots is True and the \c robots.txt file of the seed is unreachable
        @throw WEBCRAWLER-OPTION-ERROR an element of \c page_domains is not a domain
    */
    static list<hash<auto>> crawl(string seed_url, *hash<auto> opts) {
        WebCrawler c(seed_url, opts);
        return c.run();
    }

    #! Build a 0-argument closure that fetches a specific item, with item bound by value
    /** Closure-factory pattern: \c citem is THIS method's parameter, so each call to
        makeFetchTask creates a fresh activation record.  The returned closure captures
        \c citem from this fresh scope, so each task gets its own item value — even when
        called inside a foreach loop.

        @param citem the {url, depth} hash to fetch
        @return a 0-arg closure suitable for \c background or a \c start_thread launcher
    */
    private code<nothing()> makeFetchTask(hash<auto> citem) {
        return sub () {
            fetchOne(citem);
        };
    }

    #! Fetch and process a single URL
    /** Called by the background tasks.  Performs:
        1. HTTP fetch via the connection manager
        2. Rate limit detection (429/503) — atomic re-queue
        3. Content-Type and size validation
        4. Title and text extraction
        5. Link discovery and atomic check-and-claim against the visited index

        All access to the shared visited/queue/pages state is guarded by state_mutex.

        @param citem the {url, depth} hash to fetch
    */
    private fetchOne(hash<auto> citem) {
        on_exit cnt.dec();
        try {
            # Pre-fetch filter — caller can veto this URL before the network
            # round trip (denylist, cached dedup, dynamic policy, etc.).
            # Skipped URLs are dropped entirely: no body, no links, no page.
            if (should_fetch_callback && !should_fetch_callback(citem.url)) {
                return;
            }
            if (!citem.is_seed && !isAllowedByRobots(citem.url)) {
                return;
            }
            {
                # one attempt per request sent; the cap holds against a batch that was drained before it was reached
                state_mutex.lock();
                on_exit state_mutex.unlock();
                if (num_attempts >= max_attempts) {
                    # left in the queue, so that it is reported
                    queue += citem;
                    return;
                }
                ++num_attempts;
            }
            hash<auto> resp = fetcher.get(citem.url, {"User-Agent": user_agent}, extra_headers, seed,
                bool sub (string url) { return acceptRedirect(url, citem.is_seed ?? False); });

            if (resp.status_code == 429 || resp.status_code == 503) {
                # Atomic re-queue for retry: re-clear visited so the URL
                # can be re-queued and re-processed; if no request is left, the status is reported
                state_mutex.lock();
                on_exit state_mutex.unlock();
                if (num_attempts < max_attempts) {
                    ++rate_limited;
                    remove visited{citem.url};
                    queue += citem;
                    return;
                }
            }

            if (resp.status_code != 200) {
                # A rejected fetch is a failure, not a silent skip.  Dropping it
                # quietly made a whole crawl indistinguishable from a site with
                # nothing to crawl: a server answering 400 to every request
                # produced "0 crawled, 0 skipped, 0 failed" and no way to see
                # why.  Reported through error_callback so callers count and
                # log it exactly as they do a connection failure.
                try {
                    throw "WEBCRAWLER-HTTP-STATUS-ERROR",
                        sprintf("HTTP %d received fetching %y (content-type %y)",
                            resp.status_code, citem.url,
                            resp.headers."content-type" ?? "<none>");
                } catch (hash<ExceptionInfo> ex) {
                    if (error_callback) {
                        error_callback(citem.url, ex);
                    }
                }
                return;
            }
            # A successful response that is not HTML has no links that can be followed: it is reported, so that the
            # caller can tell it from a page that was not requested
            if (resp.headers."content-type" !~ /text\/html/i) {
                throw "WEBCRAWLER-CONTENT-TYPE-ERROR", sprintf("%y is not an HTML page (content-type %y)", citem.url,
                    resp.headers."content-type" ?? "<none>");
            }
            *string html = resp.body.typeCode() == NT_BINARY
                ? resp.body.toString("UTF-8") : resp.body;
            if (!html) {
                return;
            }

            *string title = HtmlExtractor::extractTitle(html);
            if (!title) {
                title = UrlNormalizer::normalize(resp.final_url);
            }

            string text = HtmlExtractor::extractText(html);
            if (text.size() < min_text_length) {
                return;
            }

            # the page is that of the target of a redirect
            string page_url = UrlNormalizer::normalize(resp.final_url);
            if (citem.is_seed && page_url != citem.url) {
                moveScope(resp.final_url);
            }
            hash<auto> page_scope;
            {
                AutoLock al(state_mutex);
                page_scope = scope;
            }
            hash<auto> page_info = {};
            page_info += {"url": page_url};
            if (page_url != citem.url) {
                page_info += {"requested_url": citem.url};
            }
            if (resp.redirect_codes) {
                page_info += {"redirect_codes": resp.redirect_codes};
            }
            if (!WebCrawler::inScope(page_url, page_scope)) {
                page_info += {"out_of_scope": True};
            }

            # Extract links into a local list (no lock held during regex work).
            # Resolve relative links against the effective (post-redirect) URL,
            # like a browser, so a directory-canonicalisation redirect (e.g.
            # /docs -> /docs/) doesn't make relative links resolve against the
            # parent directory and fall outside the crawl scope.
            hash<LinkInfo> new_links = <LinkInfo>{};
            if (citem.depth < max_depth) {
                new_links = extractLinksForUrl(html, resp.final_url, page_scope);
            }

            # Build the rich page hash for the post-fetch hook.  Includes
            # raw_body and response_headers so the callback can compute
            # content hashes, parse Last-Modified / ETag headers, etc.
            hash<auto> page = page_info + {
                "title": title,
                "content": text,
                "raw_body": html,
                "response_headers": resp.headers,
                "depth": citem.depth,
            };

            # the target of a redirect can be a page of its own in the crawl: it is reported once
            if (page_url != citem.url) {
                AutoLock al(state_mutex);
                if (visited{page_url}) {
                    return;
                }
                visited{page_url} = True;
            }

            # Run page_callback OUTSIDE the state mutex to avoid deadlocks
            # when the callback acquires its own locks (DB transaction, etc.).
            *hash<auto> result_page;
            if (page_callback) {
                result_page = page_callback(page);
            } else {
                # No callback — use the lean default schema {url, title, content}
                # to keep the in-memory pages list small for callers that just
                # want to collect everything at the end.
                result_page = page_info + {
                    "title": title,
                    "content": text,
                };
            }

            # Atomically commit the page result
            {
                AutoLock al(state_mutex);
                if (num_fetched >= max_pages) {
                    return;
                }
                # count this fetch against the cap regardless of whether the caller
                # accumulates it (streaming callers return NOTHING from page_callback)
                ++num_fetched;
                if (result_page) {
                    pages += result_page;
                }
            }
            reportLongUrls(citem.url, new_links.long_urls);
            if (new_links.truncated) {
                AutoLock al(state_mutex);
                links_dropped = True;
            }
            queueUrls(new_links.hrefs, citem.depth + 1, page_scope);
        } catch (hash<ExceptionInfo> ex) {
            # the crawl ends without this page
            if (ex.err == "WEBCRAWLER-CANCELED") {
                return;
            }
            # Request failed — drop this URL (already claimed in visited
            # so we won't retry it).  Log the error via the error_callback
            # if one was provided; otherwise the failure is silent.
            if (error_callback) {
                error_callback(citem.url, ex);
            }
        }
    }

    #! Extract links from HTML
    /** Does not touch the visited index or queue.
        Delegates HTML parsing to @ref HtmlExtractor::extractLinks() which uses
        @ref Qore::Xml::parse_html() (libxml2's lenient parser) for proper DOM handling
        including \c rel="nofollow" filtering and non-HTTP scheme exclusion.

        @param html the HTML content to parse for links
        @param page_url the URL of the page containing the links
        @param url_scope the scope of the links: longer ones are counted only if they would be requested
        @return the URLs of the links, as far as they are within the limits for a page
    */
    private hash<LinkInfo> extractLinksForUrl(string html, string page_url, hash<auto> url_scope) {
        try {
            return HtmlExtractor::extractLinks(html, page_url, {
                "max_url_length": MaxUrlLength,
                "long_url_filter": bool sub (string url) { return isLongUrlWanted(url, url_scope); },
                "max_total_size": max_links_left_size,
            });
        } catch (hash<ExceptionInfo> ex) {
            return <LinkInfo>{};
        }
    }

    #! Returns True if the URL uses a scheme that should never be crawled
    /** @param url the URL or href to check
        @return True for javascript:, mailto:, tel:, sms:, data:, vbscript:, file:,
            chrome:, about:, ftp:, ftps:
    */
    static bool hasBlockedScheme(string url) {
        string lurl = url.lwr();
        foreach string scheme in (BlockedLinkSchemes) {
            if (lurl.find(scheme) == 0) {
                return True;
            }
        }
        return False;
    }

    #! Throws unless the URL is one the crawler can fetch
    /** Only @ref CrawlableSchemes can be crawled.  A \c file:// seed is the
        common mistake: it names a local directory or file, which belongs to
        @ref WebContentUtil::LocalDocReader "LocalDocReader" instead, and would
        otherwise be rejected downstream by
        @ref WebContentUtil::SsrfFilter "SsrfFilter" as a \c "localhost" target —
        accurate about the target, but silent about the real problem.

        @param url the seed URL to check

        @throw WEBCRAWLER-UNSUPPORTED-SCHEME if the URL cannot be parsed, has no
            scheme, or uses a scheme other than \c http or \c https

        @par Example
        Dispatching a documentation source given by an operator, where the
        source may name either a site to crawl or a directory on this machine:
        @code{.py}
if (SsrfFilter::isLocalScheme(parse_url(source).protocol)) {
    pages = LocalDocReader::read(local_path);
} else {
    # throws WEBCRAWLER-UNSUPPORTED-SCHEME for sftp://, ftp://, or no scheme
    WebCrawler::checkCrawlableScheme(source);
    pages = WebCrawler::crawl(source);
}
        @endcode
    */
    static checkCrawlableScheme(string url) {
        *string scheme;
        try {
            scheme = parse_url(url).protocol;
        } catch (hash<ExceptionInfo> ex) {
            throw "WEBCRAWLER-UNSUPPORTED-SCHEME",
                sprintf("seed URL %y cannot be parsed: %s: %s", SsrfFilter::maskUrl(url), ex.err,
                    replace(ex.desc, url, SsrfFilter::maskUrl(url)));
        }
        if (!scheme.val()) {
            throw "WEBCRAWLER-UNSUPPORTED-SCHEME",
                sprintf("seed URL %y has no scheme; the crawler fetches %y URLs "
                    "only", SsrfFilter::maskUrl(url), (keys CrawlableSchemes));
        }
        if (!(CrawlableSchemes{scheme.lwr()} ?? False)) {
            throw "WEBCRAWLER-UNSUPPORTED-SCHEME",
                sprintf("seed URL %y uses scheme %y, which cannot be crawled; the "
                    "crawler fetches %y URLs only%s", SsrfFilter::maskUrl(url), scheme,
                    (keys CrawlableSchemes),
                    scheme.lwr() == "file"
                        ? " (use LocalDocReader for local documentation)" : "");
        }
    }

    #! Returns True if the URL's path ends with a blocked extension
    /** Used as a pre-fetch filter to avoid HTTP round trips on links that are
        clearly not crawlable HTML (PDFs, images, archives, etc.).

        @param url the URL to check
        @param skip_ext_set hash of blocked extensions (lowercase, no dot)
        @return True if the URL's last path segment ends with a blocked extension
    */
    static bool hasBlockedExtension(string url, hash<string, bool> skip_ext_set) {
        # Extract the path portion (strip query/fragment first)
        string path = regex_subst(url, "[?#].*$", "");
        # Last path segment
        int last_slash = path.rfind("/");
        string last = last_slash >= 0 ? path.substr(last_slash + 1) : path;
        # Extension
        int last_dot = last.rfind(".");
        if (last_dot < 0) {
            return False;
        }
        string ext = last.substr(last_dot + 1).lwr();
        return skip_ext_set{ext} ?? False;
    }
}

} # namespace WebContentUtil
