# -*- mode: qore; indent-tabs-mode: nil -*-
#! @file WebDavClientIo.qc @brief Pure-Qore WebDAV client class with async I/O

/*  WebDavClientIo.qc Copyright (C) 2026 Qore Technologies, s.r.o.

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

#! the %WebDavClientIo namespace holds all public definitions in the %WebDavClientIo module
public namespace WebDavClientIo {

#! Pure-Qore WebDAV client with async I/O via HttpClientIo
/** This class provides a WebDAV client implementation using
    \c HttpClientIo::HttpClientConnectionManager for async socket I/O with automatic protocol
    negotiation (HTTP/3 &rarr; HTTP/2 &rarr; HTTP/1.1) and connection pooling.

    Method names match @ref WebDavClient::WebDavClient so callers can switch with minimal changes.
    The @ref WebDavClient::WebDavResourceInfo and @ref WebDavClient::WebDavLockInfo result
    hashdecls are reused.

    @par Example:
    @code{.py}
WebDavClientIo client({"url": "https://webdav.example.com/files"});
list<hash<WebDavResourceInfo>> resources = client.list("/");
client.put("/test.txt", "Hello, World!");
*data content = client.get("/test.txt");
    @endcode

    @since %WebDavClientIo 1.0
*/
public class WebDavClientIo {
    public {
        #! Default connect timeout (30 seconds, matches WebDavClient)
        const DefaultConnectTimeout = 30000;

        #! Default I/O timeout (30 seconds, matches WebDavClient)
        const DefaultTimeout = 30000;
    }

    private {
        #! The base server URL with http/https scheme (no path)
        string base_url;

        #! Base path for all operations (always ends with a '/')
        string base_path = "/";

        #! Async I/O connection manager for all HTTP requests
        HttpClientIo::HttpClientConnectionManager mgr;

        #! the TLS options and the proxy of the connection managers of the client, from the options of the client
        /** Read when the client is created (the client certificate and key are loaded then) and given to every
            manager that the client creates, also the managers that close() creates again
        */
        hash<auto> conn_mgr_opts = {};

        #! Connect timeout in milliseconds
        int connect_timeout;

        #! Transfer timeout in milliseconds
        int io_timeout;

        #! HTTP protocol selector ("auto", "h1", "h2", "h3")
        *string http_protocol;

        #! Logger
        *LoggerInterface logger;

        #! Default headers for all requests; a value is converted to a string, and a list to a list of strings,
        #! which are sent as repeated headers
        hash<string, union<softstring, list<softstring>>> default_headers;

        #! Debug flag
        bool debug = False;
    }

    #! Creates the WebDavClientIo from a hash of options
    /** @param opts a hash of options:
        - \c url: (required) the WebDAV server URL; supports \c http://, \c https://,
          \c webdav://, \c webdavs://, \c webdavio://, and \c webdavios:// schemes; its path is the base path of the
          client, and a query in it is not used.  A user name and password in the URL are sent as HTTP basic
          authentication with each request, unless \c headers has an \c Authorization header
        - \c timeout: (optional) transfer timeout in milliseconds (default: 30000)
        - \c connect_timeout: (optional) connection timeout in milliseconds (default: 30000)
        - \c http_protocol: (optional) HTTP protocol to use (\c "auto", \c "h1", \c "h2",
          \c "h3"; default: \c "auto")
        - \c logger: (optional) a \c LoggerInterface object for logging
        - \c headers: (optional) extra default headers as a hash; a value that is not a string is converted to a
          string, and the elements of a list are sent as repeated headers; a hash, \c NULL or missing value raises
          \c RUNTIME-TYPE-ERROR
        - the TLS client options of @ref HttpClientIo::HttpClientTlsOptions "HttpClientTlsOptions"
          (\c ssl_verify_cert, \c ssl_ca_file, \c ssl_ca_path, \c ssl_trust_store, \c ssl_pinned_cert,
          \c ssl_cert_path, \c ssl_cert_data, \c ssl_key_path, \c ssl_key_data, \c ssl_key_password and the others
          of the list) and \c ssl_ca_cert_data: they apply to every connection of the client, also after close(); with
          \c ssl_verify_cert @ref Qore::True "True" the server's certificate is verified whatever the process-wide TLS
          verification mode is; without it, that mode applies, which verifies the server by default
        - \c proxy: the URL of the HTTP proxy that every connection of the client uses
        - \c sensitive_headers: a list of names of further headers that carry credentials: they are not sent to
          another origin on a redirect, as the headers that
          @ref Qore::HTTPClient::isCredentialHeader() "HTTPClient::isCredentialHeader()" names
    */
    constructor(hash<auto> opts) {
        string input_url = opts.url ?? "";
        if (!input_url.val()) {
            throw "WEBDAVCLIENTIO-ERROR", "missing required 'url' option";
        }

        string mapped = WebDavClientIo::mapUrl(input_url);
        *hash<HttpUrlReading> reading = get_http_url_reading(mapped);
        if (!reading) {
            throw "WEBDAVCLIENTIO-ERROR", "the 'url' option has no host";
        }
        # the requests are made with the origin of the URL, so that the connection manager pools by host and port; it
        # is never built from the parts of the URL, as an IPv6 address needs its brackets
        base_url = reading.origin;
        base_path = WebDavClient::WebDavClient::getBasePath(reading);

        connect_timeout = opts.connect_timeout ?? DefaultConnectTimeout;
        io_timeout = opts.timeout ?? DefaultTimeout;
        http_protocol = opts.http_protocol;
        logger = opts.logger;
        # the TLS client options of the caller; the client certificate and key are read now
        conn_mgr_opts = ConnectionProvider::HttpConnection::getAsyncTlsManagerOptions(opts);
        # an empty proxy URL means no proxy
        if (exists opts.proxy && (opts.proxy.typeCode() != NT_STRING || opts.proxy.val())) {
            conn_mgr_opts.proxy_url = opts.proxy;
        }
        if (exists opts.sensitive_headers) {
            conn_mgr_opts.sensitive_headers = HttpClientIo::HttpClientConnectionManager::checkSensitiveHeaderNames(
                opts.sensitive_headers);
        }

        default_headers = {};
        if (opts.headers.typeCode() == NT_HASH) {
            default_headers += opts.headers;
        }
        # the login of the URL, as base_url does not have it
        default_headers = HttpClientIo::HttpClientConnectionManager::addUrlLogin(mapped, default_headers);

        mgr = createConnectionManager();
    }

    #! Destroys the client and cleans up resources
    destructor() {
        # no value if the constructor raised an exception
        if (mgr) {
            try {
                mgr.closeAll();
            } catch (hash<ExceptionInfo> ex) {
                # code in a sandbox that does not own the manager may not close its connections, also if it releases the
                # last reference to the client: the manager closes them when it is deleted
                if (ex.err != "PERMISSION-DENIED") {
                    rethrow;
                }
            }
        }
    }

    #! Enables or disables debug output
    setDebug(bool val = True) {
        debug = val;
    }

    #! Returns the server's base URL (no path, and no user name or password)
    string getURL() {
        return base_url;
    }

    #! Closes the client and releases resources
    /** The client can be reused after calling close(); a new connection will be established
        on the next request.

        If this is refused, the client stays as it is.

        @throw PERMISSION-DENIED the calling code may not open connections, or it is restricted by a sandbox and does
        not own the connection manager of the client (see
        @ref HttpClientIo::HttpClientConnectionManager::closeAll() "HttpClientConnectionManager::closeAll()")
    */
    close() {
        # both rights are needed before anything is changed: to close the manager of the client, and to make a new one
        HttpClientIo::HttpClientConnectionManager old = mgr;
        code<nothing()> closer = old.getCloser();
        mgr = createConnectionManager();
        closer();
    }

    #! Gets the supported DAV capabilities
    /** @return a list of DAV compliance classes (e.g., \c "1", \c "2", \c "3")
    */
    list<string> options(string path = "/") {
        hash<auto> resp = mgr.request(base_url, "OPTIONS", resolvePath(path), default_headers,
            NOTHING, io_timeout);
        *string dav_header = resp.headers.dav ?? resp.headers.DAV;
        if (!dav_header) {
            return ();
        }
        return map trim($1), dav_header.split(",");
    }

    #! Lists resources in a directory using PROPFIND
    /** @param path the path to list
        @param depth \c "0" for just the resource, \c "1" for immediate children,
        \c "infinity" for all descendants

        @return a list of resource information
    */
    list<hash<WebDavClient::WebDavResourceInfo>> list(string path = "/", string depth = "1") {
        return propfind(path, depth);
    }

    #! Performs a PROPFIND request
    /** @param path the resource path
        @param depth \c "0", \c "1", or \c "infinity"
        @param properties optional list of specific properties to request

        @return a list of resource information
    */
    list<hash<WebDavClient::WebDavResourceInfo>> propfind(string path = "/", string depth = "1",
            *list<string> properties) {
        hash<auto> body;
        if (properties) {
            hash<auto> props;
            foreach string prop in (properties) {
                # a property name becomes an element name, which cannot contain a NUL character
                if (prop.contains(chr(0))) {
                    throw "MAKE-XML-ERROR", sprintf("element DAV:%s: U+0000 is not an XML 1.0 character", prop);
                }
                props{"DAV:" + prop} = NOTHING;
            }
            body = {
                "DAV:propfind": {
                    "^attributes^": {"xmlns:DAV": WebDavClient::DavNs},
                    "DAV:prop": props,
                },
            };
        } else {
            body = {
                "DAV:propfind": {
                    "^attributes^": {"xmlns:DAV": WebDavClient::DavNs},
                    "DAV:allprop": NOTHING,
                },
            };
        }

        string xml_body = make_xml(body);
        hash<auto> hdrs = default_headers + {
            "Depth": depth,
            "Content-Type": MimeTypeXml,
        };

        on_error if (debug) printf("PROPFIND error: %s\n", $1.desc);

        hash<auto> resp = mgr.request(base_url, "PROPFIND", resolvePath(path), hdrs, xml_body,
            io_timeout);

        if (resp.status_code != 207) {
            throw "WEBDAV-ERROR", sprintf("PROPFIND failed with status %d: %s",
                resp.status_code, resp.body);
        }

        return parsePropfindResponse(resp.body);
    }

    #! Downloads a file
    /** @param path the file path

        @return the file contents as binary data, or @ref NOTHING if not found

        @throw WEBDAV-ERROR if the request returns a non-2xx, non-404 status
    */
    *data get(string path) {
        hash<auto> resp = mgr.request(base_url, "GET", resolvePath(path), default_headers,
            NOTHING, io_timeout);
        if (resp.status_code == 404) {
            return NOTHING;
        }
        if (resp.status_code < 200 || resp.status_code >= 300) {
            throw "WEBDAV-ERROR", sprintf("GET failed with status %d", resp.status_code);
        }
        return resp.body;
    }

    #! Uploads a file
    /** @param path the file path
        @param content the file contents
        @param content_type optional content type (default: \c application/octet-stream)

        @return @ref True if the server says that a new resource was created, otherwise @ref False, as an existing
        resource was updated or the server answered with a redirect with status 303, which does not say which it was

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    bool put(string path, data content, *string content_type) {
        hash<auto> hdrs = default_headers + {
            "Content-Type": content_type ?? MimeTypeOctetStream,
        };
        hash<auto> resp = mgr.request(base_url, "PUT", resolvePath(path), hdrs, content, io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("PUT", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("PUT failed with status %d", resp.status_code);
        }
        # the status of the target of a redirect with status 303 is not that of the upload
        return !isAnsweredByRedirect(resp) && resp.status_code == 201;
    }

    #! Deletes a resource
    /** @param path the resource path

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    del(string path) {
        hash<auto> resp = mgr.request(base_url, "DELETE", resolvePath(path), default_headers,
            NOTHING, io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("DELETE", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("DELETE failed with status %d", resp.status_code);
        }
    }

    #! Creates a collection (directory)
    /** @param path the collection path

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    mkcol(string path) {
        hash<auto> resp = mgr.request(base_url, "MKCOL", resolvePath(path), default_headers,
            NOTHING, io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("MKCOL", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("MKCOL failed with status %d", resp.status_code);
        }
    }

    #! Copies a resource
    /** @param src source path
        @param dest destination path
        @param overwrite whether to overwrite existing resources (default: @ref True)

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    copyResource(string src, string dest, bool overwrite = True) {
        string abs_dest = base_url + resolvePath(dest);
        hash<auto> hdrs = default_headers + {
            "Destination": abs_dest,
            "Overwrite": overwrite ? "T" : "F",
        };
        hash<auto> resp = mgr.request(base_url, "COPY", resolvePath(src), hdrs, NOTHING, io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("COPY", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("COPY failed with status %d", resp.status_code);
        }
    }

    #! Moves a resource
    /** @param src source path
        @param dest destination path
        @param overwrite whether to overwrite existing resources (default: @ref True)

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    moveResource(string src, string dest, bool overwrite = True) {
        string abs_dest = base_url + resolvePath(dest);
        hash<auto> hdrs = default_headers + {
            "Destination": abs_dest,
            "Overwrite": overwrite ? "T" : "F",
        };
        hash<auto> resp = mgr.request(base_url, "MOVE", resolvePath(src), hdrs, NOTHING, io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("MOVE", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("MOVE failed with status %d", resp.status_code);
        }
    }

    #! Locks a resource
    /** @param path the resource path
        @param scope \c "exclusive" or \c "shared"
        @param owner optional owner information
        @param timeout timeout in seconds (\c 0 for infinite)
        @param depth \c "0" or \c "infinity"

        @return lock information including the lock token

        @throw WEBDAV-LOCK-ERROR the server did not lock the resource, or it can hold a lock whose token is not known:
        it answered with success, but without a \c Lock-Token header with one token, or with a redirect with status
        303 (see @ref webdavclientioredirects); \c request_sent is @ref True in the argument then
    */
    hash<WebDavClient::WebDavLockInfo> lock(string path, string scope = "exclusive", *string owner,
            int timeout = 0, string depth = "infinity") {
        hash<auto> body = {
            "DAV:lockinfo": {
                "^attributes^": {"xmlns:DAV": WebDavClient::DavNs},
                "DAV:lockscope": scope == "exclusive"
                    ? {"DAV:exclusive": NOTHING}
                    : {"DAV:shared": NOTHING},
                "DAV:locktype": {"DAV:write": NOTHING},
            },
        };
        if (owner) {
            body."DAV:lockinfo"."DAV:owner" = {"DAV:href": owner};
        }
        string xml_body = make_xml(body);

        hash<auto> hdrs = default_headers + {
            "Depth": depth,
            "Content-Type": MimeTypeXml,
        };
        if (timeout > 0) {
            hdrs.Timeout = sprintf("Second-%d", timeout);
        } else {
            hdrs.Timeout = "Infinite";
        }

        hash<auto> resp = mgr.request(base_url, "LOCK", resolvePath(path), hdrs, xml_body,
            io_timeout);

        # there is no answer with a lock token, whatever the target of the redirect answers
        if (isAnsweredByRedirect(resp)) {
            throwAnswered("LOCK", resp.status_code);
        }

        if (resp.status_code < 200 || resp.status_code >= 300 || resp.status_code == 207) {
            throw "WEBDAV-LOCK-ERROR", sprintf("LOCK failed with status %d", resp.status_code);
        }

        return <WebDavClient::WebDavLockInfo>{
            "token": getLockToken(resp.status_code, resp.headers."lock-token"),
            "scope": scope,
            "type": "write",
            "depth": depth,
            "owner": owner,
            "timeout": timeout,
        };
    }

    #! Unlocks a resource
    /** @param path the resource path
        @param token the lock token

        @throw WEBDAV-ERROR if the server returns a non-2xx status, or if it answered the request with a redirect with
        status 303 whose target did; see @ref webdavclientioredirects
    */
    unlock(string path, string token) {
        hash<auto> hdrs = default_headers + {
            "Lock-Token": sprintf("<%s>", token),
        };
        hash<auto> resp = mgr.request(base_url, "UNLOCK", resolvePath(path), hdrs, NOTHING,
            io_timeout);
        if (resp.status_code < 200 || resp.status_code >= 300) {
            if (isAnsweredByRedirect(resp)) {
                throwAnswered("UNLOCK", resp.status_code);
            }
            throw "WEBDAV-ERROR", sprintf("UNLOCK failed with status %d", resp.status_code);
        }
    }

    #! Checks if a resource exists
    /** @param path the resource path

        @return @ref True if the resource exists, @ref False otherwise
    */
    bool exists(string path) {
        hash<auto> resp = mgr.request(base_url, "HEAD", resolvePath(path), default_headers,
            NOTHING, io_timeout);
        if (resp.status_code == 404) {
            return False;
        }
        if (resp.status_code < 200 || resp.status_code >= 300) {
            throw "WEBDAV-ERROR", sprintf("HEAD failed with status %d", resp.status_code);
        }
        return True;
    }

    #! Returns @ref True if a redirect with status 303 was followed: its target is requested with \c GET
    private static bool isAnsweredByRedirect(hash<auto> resp) {
        foreach hash<auto> hop in (resp.redirects) {
            if (hop.status_code == 303) {
                return True;
            }
        }
        return False;
    }

    #! Returns the text for an error after a request that the server answered with a redirect with status 303
    private static string getAnsweredText(string method) {
        return sprintf("the server answered the %s request with a redirect (HTTP 303), so it got the request and "
            "can have performed it%s", method,
            method == "LOCK" ? "; it can hold a lock whose token is not known" : "");
    }

    #! Raises the error for a request that the server answered with a redirect with status 303
    /** @param method the HTTP method of the request
        @param target_status the status of the answer of the target of the redirect

        @throw WEBDAV-ERROR always, or \c WEBDAV-LOCK-ERROR for \c LOCK
    */
    private static throwAnswered(string method, int target_status) {
        throw method == "LOCK" ? "WEBDAV-LOCK-ERROR" : "WEBDAV-ERROR",
            sprintf("%s; the target of the redirect, which was requested with GET, answered with status %d",
                getAnsweredText(method), target_status), {
                "status_code": 303,
                "target_status_code": target_status,
                "request_sent": True,
            };
    }

    #! Returns the lock token of a successful answer to \c LOCK
    /** Only the \c Lock-Token header gives the token of the new lock (RFC 4918 section 9.10.1): the body lists the
        locks of the resource, which can be those of others

        @param status the status of the answer
        @param header the value of the \c Lock-Token header, if any

        @return the token without angle brackets

        @throw WEBDAV-LOCK-ERROR the header is missing or gives no single token
    */
    private static string getLockToken(int status, auto header) {
        if (header.typeCode() == NT_STRING
            && (*list<*string> m = (header =~ x/^\s*(<?)([^<>\s]+)(>?)\s*$/)) && m[0].size() == m[2].size()) {
            return m[1];
        }
        # the value is not given, as it can have the token of a lock
        throw "WEBDAV-LOCK-ERROR", sprintf("the server answered the LOCK request with status %d, but without a usable "
            "Lock-Token header; it can hold a lock whose token is not known", status), {
                "status_code": status,
                "request_sent": True,
            };
    }

    #! Resolves a path relative to the base path and percent-encodes it; percent-encoded octets in it are kept
    private string resolvePath(string path) {
        return WebDavClient::WebDavClient::encodePath(path =~ /^\// ? path : base_path + path, True);
    }

    #! Parses a PROPFIND response into a list of resource records
    private list<hash<WebDavClient::WebDavResourceInfo>> parsePropfindResponse(auto body) {
        if (!body) {
            return ();
        }
        hash<auto> xml;
        if (body.typeCode() == NT_STRING || body.typeCode() == NT_BINARY) {
            xml = parse_xml(body, XPF_PRESERVE_ORDER);
        } else {
            xml = body;
        }
        list<hash<WebDavClient::WebDavResourceInfo>> result = ();
        *auto responses = xml."DAV:multistatus"."DAV:response";
        if (!responses) {
            return result;
        }
        if (responses.typeCode() != NT_LIST) {
            responses = (responses,);
        }
        foreach hash<auto> resp in (responses) {
            result += parseResourceResponse(resp);
        }
        return result;
    }

    #! Parses a single PROPFIND response element into a resource info hash
    private hash<WebDavClient::WebDavResourceInfo> parseResourceResponse(hash<auto> resp) {
        string href = resp."DAV:href" ?? "";
        hash<auto> props;
        auto propstats = resp."DAV:propstat";
        if (propstats.typeCode() != NT_LIST) {
            propstats = (propstats,);
        }
        foreach auto propstat in (propstats) {
            if (propstat.typeCode() != NT_HASH) {
                continue;
            }
            *string status = propstat."DAV:status";
            if (status && status =~ /200/) {
                props = propstat."DAV:prop";
                break;
            }
        }
        bool is_collection = props."DAV:resourcetype".hasKey("DAV:collection");
        return <WebDavClient::WebDavResourceInfo>{
            "href": href,
            # the methods of this client take percent-encoded paths
            "path": WebDavClient::WebDavClient::getResourcePath(href, True),
            "displayname": props."DAV:displayname",
            "type": is_collection ? "collection" : "file",
            "contenttype": props."DAV:getcontenttype",
            "contentlength": props."DAV:getcontentlength" ? int(props."DAV:getcontentlength") : NOTHING,
            "lastmodified": parseDate(props."DAV:getlastmodified"),
            "creationdate": parseDate(props."DAV:creationdate"),
            "etag": props."DAV:getetag",
        };
    }

    #! Parses an HTTP-format date string into a Qore date, or @ref NOTHING if unparseable
    private *date parseDate(*string str) {
        if (!str) {
            return NOTHING;
        }
        try {
            return date(str);
        } catch (hash<ExceptionInfo> ex) {
            return NOTHING;
        }
    }

    #! Internal: Creates a new HttpClientConnectionManager
    private HttpClientIo::HttpClientConnectionManager createConnectionManager() {
        hash<HttpClientIo::HttpClientConnectionManagerOptions> mgr_opts =
            <HttpClientIo::HttpClientConnectionManagerOptions>{
                "connect_timeout": connect_timeout,
                "request_timeout": io_timeout,
                "protocol": http_protocol ?? "auto",
            };
        mgr_opts += conn_mgr_opts;
        return new HttpClientIo::HttpClientConnectionManager(mgr_opts);
    }

    #! Internal: Maps webdav-style URL schemes to http/https
    private static string mapUrl(string input_url) {
        if (input_url =~ /^webdavios:/) {
            return regex_subst(input_url, "^webdavios:", "https:");
        }
        if (input_url =~ /^webdavio:/) {
            return regex_subst(input_url, "^webdavio:", "http:");
        }
        if (input_url =~ /^webdavs:/) {
            return regex_subst(input_url, "^webdavs:", "https:");
        }
        if (input_url =~ /^webdav:/) {
            return regex_subst(input_url, "^webdav:", "http:");
        }
        return input_url;
    }
}

} # namespace WebDavClientIo
