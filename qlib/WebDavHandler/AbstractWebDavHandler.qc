# -*- mode: qore; indent-tabs-mode: nil -*-

/*  WebDavHandler module Copyright 2019 - 2026 Qore Technologies, s.r.o.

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

#! Main public WebDavHandler namespace
public namespace WebDavHandler {
#! PROPPATCH action info
public hashdecl PropPatchActionInfo {
    #! Action
    string action;
    #! Namespace
    string ns;
    #! Property
    string prop;
    #! Value
    auto val;
}

#! WebDAV lock information structure
public hashdecl WebDavLockInfo {
    #! Unique lock token URI (e.g., "urn:uuid:...")
    string token;
    #! Resource path being locked
    string resource;
    #! Lock scope: "exclusive" or "shared"
    string scope;
    #! Lock type: currently only "write" per RFC 4918
    string type;
    #! Lock depth: "0" or "infinity"
    string depth;
    #! Lock owner information (from request)
    auto owner;
    #! Timeout value in seconds (0 = infinite)
    int timeout;
    #! Expiration timestamp
    date expires;
    #! User who created the lock (from auth context)
    *string user;
    #! The URL path of the lock root, as requested; the lock discovery reports it (RFC 4918 section 14.12)
    /** @since %WebDavHandler 1.3
    */
    *string href;
}

#! Abstract WebDavHandler interface class
public class AbstractWebDavHandler inherits public HttpServer::AbstractHttpRequestHandler {
    public {
        #! A hash of all supported WebDavHandler methods mapped to method names
        const RequestMethods = {
            "OPTIONS": "handleOptions",
            "GET": "handleGet",
            "HEAD": "handleHead",
            "POST": "handlePost",
            "PUT": "handlePut",
            "DELETE": "handleDelete",
            "COPY": "handleCopy",
            "MOVE": "handleMove",
            "LOCK": "handleLock",
            "UNLOCK": "handleUnlock",
            "MKCOL": "handleMkcol",
            "PROPFIND": "handlePropfind",
            "PROPPATCH": "handleProppatch",
        };

        #! A hash of methods that require a Destination header
        const DestMethods = {
            "COPY": True,
            "MOVE": True,
        };

        #! List of WebDavHandler methods in a string suitable for use in HTTP responses
        const AllowHeaderValue = RequestMethods.keys().join(",");

        #! List of WebDavHandler methods
        const MethodList = keys RequestMethods;

        #! PROPPATCH action: remove
        const PPA_Remove = "R";

        #! PROPPATCH action: set
        const PPA_Set = "S";

        #! Default body-streaming threshold in bytes
        /** Request bodies for \c PUT and \c POST whose size exceeds this threshold (or whose
            size is unknown because of \c "Transfer-Encoding: chunked") are delivered to the
            handler as a stream rather than buffered in memory. The default is 4 MB; override
            per-instance via @ref setBodyStreamingThreshold().

            @since %WebDavHandler 1.3
        */
        const BodyStreamingThreshold = 4 * 1024 * 1024;

        #! Default per-chunk read timeout used by @ref streamBodyToOutputStream() (5 minutes)
        /** @since %WebDavHandler 1.3
        */
        const DefaultStreamingTimeout = 5m;
    }

    private {
        #! the per-instance body-streaming threshold (bytes); see @ref BodyStreamingThreshold
        int body_streaming_threshold = BodyStreamingThreshold;
    }

    private {
        #! The property handler object
        AbstractWebDavPropertyHandler property_handler;

        #! The virtual base path for resources served by the WebDavHandler handler
        string virtual_base_path;

        #! The Logger for this object
        Logger logger;
    }

    #! Drains the streaming request body into the supplied output stream
    /** Used by per-method handlers (typically @c PUT and @c POST) when the framework has
        opted in to body streaming via @ref wantsBodyStreaming() and therefore did not
        buffer the body. Branches on @c cx."header-info" to pick the protocol-specific
        async-I/O reader so callers don't touch protocol-specific APIs:

        - <b>HTTP/3</b>: loops @ref Qore::Socket::readQuicStreamDataBlock() until it
          returns @ref NOTHING (end-of-stream); a body exceeding the server's maximum request
          body size fails with \c HTTP-BODY-TOO-LARGE after the data buffered until then
        - <b>HTTP/2</b>: obtains the server-owned @ref Qore::Thread::Queue "Queue" with
          \c cx."header-info".open_body_queue() when the server offers it (falling back to
          registering an unlimited Queue with \c cx."header-info".register_body_queue(q) on
          older %Qore versions) and drains it completely before returning: each binary value is a
          chunk of the body, @ref NOTHING ends it, and a hash with \c err and \c desc keys
          (\c HTTP-BODY-TOO-LARGE) ends a body exceeding the server's maximum request body
          size and is raised as an exception; if the drain stops early, the body read is
          cancelled with \c cx."header-info".cancel_body_queue() when available or
          @ref Qore::Thread::Queue::setError() "Queue::setError()" otherwise, so the
          server discards the rest of the body
        - <b>Size limit</b>: a streaming handler enforces the total body size itself; when
          \c cx."header-info".max_request_body_size is a positive limit (the server's effective
          maximum request body size), a body exceeding it fails with \c HTTP-BODY-TOO-LARGE
          after the data up to the limit has been written, and the rest of the body is not read
        - <b>HTTP/1.1</b>: the framework buffers HTTP/1.1 bodies before invoking the
          handler regardless of @ref wantsBodyStreaming(), so streaming is effectively a
          no-op here; callers will not normally reach this branch with HTTP/1.1

        @param cx the request context
        @param hdr the request headers
        @param out the destination output stream; chunks are written as they arrive
        @param io_timeout per-chunk read timeout (default @ref DefaultStreamingTimeout)

        @throw WEBDAV-STREAMING-ERROR the streaming context could not be resolved (e.g.
        \c stream_id missing from \c cx."header-info" on a request the framework chose to
        stream), or the HTTP/2 body queue delivered an unexpected value
        @throw HTTP-BODY-TOO-LARGE the body exceeds the server's maximum request body size;
        the data before the limit has been written to \a out
        @throw QUEUE-TIMEOUT no HTTP/2 body data arrived within \a io_timeout
        @throw QUIC-STREAM-TIMEOUT no HTTP/3 body data arrived within \a io_timeout

        @since %WebDavHandler 1.3
    */
    static streamBodyToOutputStream(hash<auto> cx, hash<auto> hdr, Qore::OutputStream out,
            timeout io_timeout = DefaultStreamingTimeout) {
        *hash<auto> hi = cx."header-info";
        # the total size limit that a streaming handler enforces itself; 0 for no limit
        int limit = hi.max_request_body_size.typeCode() == NT_INT ? hi.max_request_body_size : 0;
        int total = 0;
        if (hi.http3 && hi.sock instanceof Qore::Socket && exists hi.session_id && exists hi.stream_id) {
            Qore::Socket sock = hi.sock;
            int sid = hi.session_id;
            int strm = hi.stream_id;
            while (True) {
                *binary chunk = sock.readQuicStreamDataBlock(sid, strm, io_timeout);
                if (!exists chunk) {
                    break;
                }
                checkBodySize(\total, chunk.size(), limit);
                out.write(chunk);
            }
            return;
        }
        if (hi.http2 && (hi.open_body_queue.callp() || hi.register_body_queue.callp())) {
            Qore::Thread::Queue q;
            *code<nothing(string, string)> cancel_q;
            if (hi.open_body_queue.callp()) {
                # prefer the server-owned bounded Queue so sandboxed handlers of a registered server can stream
                # without registering their own Queue on Http2PollOperationBase (qore#9767); drained before return
                q = hi.open_body_queue();
                if (hi.cancel_body_queue.callp()) {
                    cancel_q = hi.cancel_body_queue;
                }
            } else {
                # fallback for older Qore without open_body_queue: the I/O thread pushes into an unlimited queue
                q = new Qore::Thread::Queue();
                hi.register_body_queue(q);
            }
            # an abandoned read discards the rest of the body instead of buffering it
            on_error {
                if (cancel_q) {
                    cancel_q("WEBDAV-STREAMING-CANCELLED", "the request body read was abandoned");
                } else {
                    q.setError("WEBDAV-STREAMING-CANCELLED", "the request body read was abandoned");
                }
            }
            while (True) {
                auto chunk = q.get(io_timeout);
                switch (chunk.typeCode()) {
                    case NT_BINARY:
                        checkBodySize(\total, chunk.size(), limit);
                        out.write(chunk);
                        break;
                    case NT_NOTHING:
                        return;
                    case NT_HASH:
                        # the server stopped buffering a body that exceeds its maximum request body size
                        if (chunk.err.typeCode() == NT_STRING) {
                            throw chunk.err, chunk.desc ?? "the request body could not be read";
                        }
                        # fall through: not an error record
                    default:
                        throw "WEBDAV-STREAMING-ERROR", sprintf("the HTTP/2 request body queue delivered an "
                            "unexpected %s value", chunk.type());
                }
            }
        }
        throw "WEBDAV-STREAMING-ERROR", sprintf("could not resolve a streaming-body context "
            "in cx.\"header-info\" for method %y on a request the framework chose to stream; "
            "header-info keys: %y", hdr.method, keys hi);
    }

    # adds a chunk to the size of a streamed body; throws HTTP-BODY-TOO-LARGE when it exceeds the limit
    private static checkBodySize(reference<int> total, int size, int limit) {
        total += size;
        if (limit > 0 && total > limit) {
            throw "HTTP-BODY-TOO-LARGE", sprintf("the request body exceeds the maximum request body size of %d "
                "bytes", limit);
        }
    }

    #! Returns the response for a request body that could not be read, or NOTHING for other errors
    /** @param ex an exception raised by @ref streamBodyToOutputStream()
        @return a <tt>413 Content Too Large</tt> response for a body exceeding the server's maximum
        request body size (\c HTTP-BODY-TOO-LARGE), a <tt>408 Request Timeout</tt> response when
        the body stopped arriving (\c QUEUE-TIMEOUT, \c QUIC-STREAM-TIMEOUT), otherwise
        @ref NOTHING

        @since %WebDavHandler 1.3
    */
    static *hash<HttpResponseInfo> getBodyReadErrorResponse(hash<ExceptionInfo> ex) {
        switch (ex.err) {
            case "HTTP-BODY-TOO-LARGE":
                return <HttpResponseInfo>{"code": 413, "body": ex.desc};
            case "QUEUE-TIMEOUT":
            case "QUIC-STREAM-TIMEOUT":
                return <HttpResponseInfo>{"code": 408, "body": ex.desc};
        }
    }

    #! Sets the body-streaming threshold for this handler instance
    /** Bodies of @c PUT or @c POST requests larger than this are delivered to the handler
        via @ref wantsBodyStreaming() instead of being fully buffered. See
        @ref BodyStreamingThreshold for the default.

        @param threshold the new threshold in bytes; pass \c 0 to stream every PUT/POST body
        regardless of size

        @since %WebDavHandler 1.3
    */
    setBodyStreamingThreshold(int threshold) {
        body_streaming_threshold = threshold;
    }

    #! Returns the currently configured body-streaming threshold in bytes
    /** @return the body-streaming threshold in bytes; \c 0 means that every PUT/POST body is streamed

        @since %WebDavHandler 1.3
    */
    int getBodyStreamingThreshold() {
        return body_streaming_threshold;
    }

    #! Returns @ref True for PUT/POST requests whose body should be delivered as a stream
    /** Override of @ref HttpServer::AbstractHttpRequestHandler::wantsBodyStreaming() that
        opts in to incremental delivery for PUT and POST bodies that are either chunked
        (\c "Transfer-Encoding: chunked") or larger than @ref body_streaming_threshold.
        Smaller / fixed-size requests stay buffered (the handler receives the full body in
        the @c body argument), which is faster for small uploads and for non-bulk methods
        like @c PROPFIND or @c LOCK.

        @param cx the request context
        @param hdr the request headers
        @return @ref True if the framework should deliver the body as a stream
    */
    bool wantsBodyStreaming(hash<auto> cx, hash<auto> hdr) {
        if (hdr.method != "PUT" && hdr.method != "POST") {
            return False;
        }
        if (hdr."transfer-encoding" == "chunked") {
            return True;
        }
        *string clen_str = hdr."content-length";
        if (!exists clen_str) {
            return False;
        }
        return int(clen_str) > body_streaming_threshold;
    }

    #! Creates the object with an empty logger and an in-memory property handler
    /** @param auth the authentication object to use to authenticate connections
    */
    constructor(*AbstractAuthenticator auth) : AbstractHttpRequestHandler(auth, False) {
        init(new Logger("WebDAV", LoggerLevel::getLevelInfo()), new InMemoryWebDavPropertyHandler(), "/");
    }

    #! Creates the object with the given argument and an in-memory property handler
    /** @param auth the authentication object to use to authenticate connections
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is text, not percent-encoded
    */
    constructor(*AbstractAuthenticator auth, string virtual_relative_path_base) 
          : AbstractHttpRequestHandler(auth, False) {
        init(new Logger("WebDAV", LoggerLevel::getLevelInfo()), new InMemoryWebDavPropertyHandler(), 
          virtual_relative_path_base);
    }

    #! Creates the object with the given arguments
    /** @param auth the authentication object to use to authenticate connections
        @param property_handler to handle properties
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is text, not percent-encoded
    */
    constructor(*AbstractAuthenticator auth, AbstractWebDavPropertyHandler property_handler,
            string virtual_relative_path_base = "/") : AbstractHttpRequestHandler(auth, False) {
        init(new Logger("WebDAV", LoggerLevel::getLevelInfo()), property_handler, virtual_relative_path_base);
    }

    #! Creates the object with the given arguments
    /** @param auth the authentication object to use to authenticate connections
        @param logger the logger
        @param property_handler to handle properties
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is text, not percent-encoded
    */
    constructor(*AbstractAuthenticator auth, Logger logger, AbstractWebDavPropertyHandler property_handler
                = new InMemoryWebDavPropertyHandler(),
            string virtual_relative_path_base = "/") : AbstractHttpRequestHandler(auth, False) {
        init(logger, property_handler, virtual_relative_path_base);
    }

    #! Returnd a list of WebDavHandler methods
    list<string> getHttpMethods() {
        return MethodList;
    }

    #! Replace the logger
    setLogger(Logger logger) {
        self.logger = logger;
        property_handler.setLogger(logger);
    }

    #! Handles HTTP/WebDavHandler requests and returns the response
    /** Implements the modern 3-arg handler signature; the framework handles all socket I/O
        asynchronously and dispatches handler invocation onto a thread pool worker. The handler
        receives the fully-buffered request body in @a body for non-streaming requests; the
        response is returned by setting @ref HttpServer::HttpResponseInfo fields (use \c body /
        \c chunked_body / \c send_callback for streaming responses).
    */
    hash<HttpResponseInfo> handleRequest(hash<auto> cx, hash<auto> hdr, *data body) {
        if (*string method = RequestMethods{hdr.method}) {
            # each request has its own namespace prefixes, also when it has no XML body
            nsinfo = hash<NsInfo>{};
            # the paths are decoded and checked before anything else is done
            try {
                # parse destination path if needed
                if (DestMethods{hdr.method}) {
                    if (!exists hdr.destination) {
                        return response(400, "WebDAV request missing 'Destination' header for method %y", hdr.method);
                    }
                    # a Destination is a URI reference, which has no control character (RFC 4918 section 10.3)
                    if (hdr.destination.typeCode() == NT_STRING && hdr.destination =~ /[\x00-\x1f\x7f]/) {
                        return response(400, "invalid WebDAV 'Destination' header %y", hdr.destination);
                    }
                    cx.webdav_dest_path = getRealPath(hdr.destination);
                }
                # parse source path
                cx.webdav_path = getRealPath(cx.raw_path);
            } catch (hash<ExceptionInfo> ex) {
                # a request (source or Destination) path that resolves outside the handler's root is refused for
                # every method, so a client cannot read, write, or delete files outside the served directory
                if (ex.err == "WEBDAVHANDLER-FORBIDDEN") {
                    return response(403, "%s", ex.desc);
                }
                if (ex.err == "WEBDAVHANDLER-PATH-ERROR") {
                    return response(400, "%s", ex.desc);
                }
                rethrow;
            }
            *hash<HttpResponseInfo> rv = checkAuth(hdr.method, cx, hdr, body);
            # only an authorized client is told that a path is not served
            if (!rv && exists cx.webdav_dest_path && !isServed(cx.webdav_dest_path)) {
                rv = response(403, "%s", sprintf("%y is not available", hdr.destination));
            }
            if (!rv && !isServed(cx.webdav_path)) {
                rv = response(404, "%s", sprintf("%y is not available", cx.raw_path));
            }
            if (!rv) {
                rv = checkPreconditions(cx, hdr);
            }
            if (!rv) {
                rv = call_object_method(self, method, cx, hdr, body);
            }
            # MUST have a Content-Length header in the response, even for HTTP responses that cannot return a msg body
            if (!rv.body && !rv.hdr."Content-Length" && !rv.hdr."Transfer-Encoding") {
                rv.hdr."Content-Length" = "0";
            }
            return rv;
        }

        return response(405, "Method Not Allowed");
    }

    #! Checks the preconditions of a request before its method is called
    /** Handlers that support locking evaluate the \c If header and enforce write locks here (RFC 4918 sections 7
        and 10.4).

        @param cx the call context, with \c webdav_path and, for \c COPY and \c MOVE, \c webdav_dest_path
        @param hdr the request headers

        @return a response that ends the request, or @ref nothing to call the method; this base class method returns
        @ref nothing

        @since %WebDavHandler 1.3
    */
    private *hash<HttpResponseInfo> checkPreconditions(hash<auto> cx, hash<auto> hdr) {
    }

    #! Returns the path that a request target or a URL names, relative to the virtual base path
    /** Every path of a request is read with this method: the request path, the \c Destination header and the resources
        of an \c If header

        @param raw_path the path or URL as received

        @return the decoded path (see @ref decodePath()) without any virtual base path (set in the constructor)

        @throw WEBDAVHANDLER-PATH-ERROR the path cannot be used; see @ref decodePath()
    */
    string getRelativePath(string raw_path) {
        string path = decodePath(raw_path);
        path =~ s/^\/+//;
        if (virtual_base_path == "") {
            return path;
        }
        if (path == virtual_base_path) {
            return "";
        }
        int len = virtual_base_path.length() + 1;
        return path.substr(0, len) == virtual_base_path + "/" ? path.substr(len - 1) : path;
    }

    #! Returns the decoded path of a request target or a URL
    /** Percent-encoded characters are decoded once; any scheme, authority, query and fragment are removed

        @param uri an absolute path or a URL as received

        @return the decoded path

        @throw WEBDAVHANDLER-PATH-ERROR the path has an invalid percent-encoding or characters that are not valid in
        the character encoding, an encoded \c "/", a NUL character, or a \c ".." segment

        @since %WebDavHandler 1.5
    */
    static string decodePath(string uri) {
        string path;
        try {
            path = (uri =~ x/^(?:[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/[^\/?#]*)?([^?#]*)/)[0] ?? "";
            if (path =~ /%(?![0-9a-fA-F]{2})/) {
                throw "WEBDAVHANDLER-PATH-ERROR", "it has an invalid percent-encoding";
            }
            # it would be a separator after the decoding
            if (path =~ /%2f/i) {
                throw "WEBDAVHANDLER-PATH-ERROR", "it has an encoded \"/\"";
            }
            path = decode_url(path);
            if (path.find(chr(0)) >= 0) {
                throw "WEBDAVHANDLER-PATH-ERROR", "it has a NUL character";
            }
            if (path =~ /(^|\/)\.\.(\/|$)/) {
                throw "WEBDAVHANDLER-PATH-ERROR", "it has a \"..\" segment";
            }
        } catch (hash<ExceptionInfo> ex) {
            throw "WEBDAVHANDLER-PATH-ERROR", sprintf("the path %y cannot be used: %s", uri,
                ex.err == "WEBDAVHANDLER-PATH-ERROR" ? ex.desc : "it cannot be decoded");
        }
        return path;
    }

    #! Returns a path percent-encoded, as responses give it
    /** All characters except ASCII letters and digits and \c "/", \c "-", \c ".", \c "_" and \c "~" are encoded, so
        that @ref decodePath() returns the same path again

        @param path a decoded path

        @return the encoded path

        @since %WebDavHandler 1.5
    */
    static string encodePath(string path) {
        return replace(replace(replace(encode_url(path, True), "%2F", "/"), "%7E", "~"), chr(0x7f), "%7F");
    }

    #! Returns the path of the request for the responses, always with the same percent-encoding
    /** @param cx the call context

        @since %WebDavHandler 1.5
    */
    private string getHref(hash<auto> cx) {
        return encodePath(decodePath(cx.raw_path));
    }

    #! Returns a hash that can be used as an HTTP response with the given HTTP response code and response message
    hash<HttpResponseInfo> response(int response_code = 200, data msg = "OK") {
        return new hash<HttpResponseInfo>({
            "code": response_code,
            "body": vsprintf(msg, argv),
        });
    }

    #! Returns a hash that can be used as an HTTP response with the given HTTP response code and response headers
    hash<HttpResponseInfo> response(int response_code = 200, hash<auto> hdr) {
        return new hash<HttpResponseInfo>({
            "code": response_code,
            "hdr": hdr,
        });
    }

    #! Returns a hash that can be used as an HTTP response with a 400 response code and response message
    hash<HttpResponseInfo> resp400(data msg = "Bad Request") {
        return response(400, msg);
    }

    #! Returns a hash that can be used as an HTTP response with a 404 response code and response message
    hash<HttpResponseInfo> resp404() {
        return response(404, "Resource Does Not Exist");
    }

    #! Returns a hash that can be used as an HTTP response with a 500 response code and response message
    hash<HttpResponseInfo> resp500(data msg = "General Server Error") {
        return response(500, msg);
    }

    #! Returns a hash that can be used as an HTTP response with a 501 response code and response message
    hash<HttpResponseInfo> resp501() {
        return response(501, "Not Implemented");
    }

    #! Common constructor code
    private init(Logger logger, AbstractWebDavPropertyHandler property_handler,
            string virtual_relative_path_base = "/") {
        self.logger = logger;
        self.property_handler = property_handler;
        property_handler.setLogger(logger);
        virtual_base_path = normalize_dir(virtual_relative_path_base, "/")[1..] ?? "";
    }

    #! Converts a request path to a normalized real path on the filesystem in the root WebDavHandler directory
    /** @param raw_path the path or URL as received; it is read with @ref getRelativePath()

        @throw WEBDAVHANDLER-FORBIDDEN the path cannot be served
        @throw WEBDAVHANDLER-PATH-ERROR the path cannot be used; see @ref decodePath()
    */
    private string getRealPath(string raw_path) {
        string path = getRelativePath(raw_path);
        path = normalize_dir(path, "/");
        if (path =~ /\/$/) {
            splice path, -1;
        }
        return path;
    }

    #! Checks if the request is authorized; if not, this method must return a value
    /** Override this in a subclass to implement authorization controls
    */
    private *hash<HttpResponseInfo> checkAuth(string method, hash<auto> cx, hash<auto> hdr, *data body) {
        # this method intentionally left blank: all requests are authorized
    }

    #! Returns @ref True if the property handler uses the file for itself, so that it is not served
    /** @param path a normalized path in the local file system

        @since %WebDavHandler 1.5
    */
    private bool isHandlerPath(string path) {
        return property_handler.isOwnPath(path);
    }

    #! Returns @ref True if a path can name a resource
    /** There is no resource with another path, and none can be made: a request for it is answered with
        <tt>404 Not Found</tt>, and one with it as the \c Destination with <tt>403 Forbidden</tt>

        @param path a normalized path in the local file system

        @since %WebDavHandler 1.5
    */
    private bool isServed(string path) {
        return !isHandlerPath(path);
    }

    #! Copies all properties from the given source URL to the target URL
    private copyProperties(string source_url, string target_url) {
        property_handler.cp(source_url, target_url);
    }

    #! Moves all properties from the given source URL to the target URL
    private moveProperties(string source_url, string target_url) {
        property_handler.move(source_url, target_url);
    }

    #! Deletes all properties from the given URL
    private deleteProperties(string source_url) {
        property_handler.delAll(source_url);
    }

    #! Returns a hash that can be serialized to an XML string for a PROPFIND request
    private hash<auto> preparePropFindXmlResponse(string local_path, string href, bool is_collection,
            hash<auto> base_props, bool all_props = False, *hash<string, hash<string, bool>> additional_props) {
        # maps from status code -> namespace -> prop
        hash code_map;

        # handle additonal props from the Property Handler
        hash<auto> rv_props;
        if (all_props) {
            rv_props{DavNs}."DAV:resourcetype" = is_collection ? {"DAV:collection": NOTHING} : NOTHING;
            rv_props{DavNs} += base_props; #map {$1.key: $1.value}, base_props.pairIterator();

            # add all user props for the href
            rv_props += property_handler.getAll(local_path);
        } else {
            if (*hash<auto> def_prop_map = remove additional_props{DavNs}) {
                if (remove def_prop_map.resourcetype) {
                    rv_props{DavNs}."DAV:resourcetype" = is_collection ? {"DAV:collection": NOTHING} : NOTHING;
                }
                list<string> def_props = map DavNs + $1, keys def_prop_map;
                rv_props{DavNs} += map {$1.key: $1.value}, base_props{def_props}.pairIterator();

                # add 404 response for not found properties
                if (*list<string> missing = keys (def_prop_map -
                    ((map ($1 =~ x/^DAV:(.*)$/)[0], keys rv_props{DavNs}) ?? ""))) {
                    map code_map."404"{DavNs}{$1} = NOTHING, missing;
                }
            }
            foreach hash<auto> i in (additional_props.pairIterator()) {
                rv_props{i.key} = property_handler.get(local_path, i.key, keys i.value);

                # add 404 response for not found properties
                if (*list<string> missing = keys (i.value - ((keys rv_props{i.key}) ?? ""))) {
                    map code_map."404"{i.key}{$1} = NOTHING, missing;
                }
            }
        }

        code doprop = auto sub (reference<hash<auto>> h, string key, auto value) {
            if (base_props{key}.typeCode() == NT_DATE) {
                h{key} = value.format("YYYY-MM-DDTHH:mm:SS.uuZ");
            } else {
                h{key} = value;
            }
        };

        if (rv_props{DavNs}) {
            hash<auto> ph;
            map doprop(\ph, $1.key, $1.value), rv_props{DavNs}.pairIterator();
            if (ph) {
                code_map."200"{DavNs} = ph;
            }
        }
        foreach hash<auto> i in ((rv_props - DavNs).pairIterator()) {
            hash<auto> ph;
            map doprop(\ph, $1.key, $1.value), i.value.pairIterator();
            if (ph) {
                code_map."200"{i.key} = ph;
            }
        }

        return propStatXmlHash(href, code_map);
    }

    private hash<auto> propStatXmlHash(string href, *hash<auto> code_map) {
        int num = 1;
        hash<string, string> ps_attr;

        # this must be "hash"; cannot be "hash<auto>"
        hash res."DAV:href" = href;

        res."DAV:propstat" = ();
        foreach hash<auto> i in (code_map.pairIterator()) {
            string msg = getStatusMessage(i.key);
            hash<auto> propstat;
            foreach hash<auto> pi in (i.value.pairIterator()) {
                if (pi.key && pi.key != DavNs) {
                    string nspfx = getNsPrefix(pi.key);
                    ps_attr += {("xmlns:" + nspfx[0..(nspfx.length() - 2)]): pi.key};

                    map combineValue(\propstat."DAV:prop"{nspfx + $1.key}, $1.value), pi.value.pairIterator();
                } else {
                    propstat."DAV:prop" += pi.value;
                }
            }
            res."DAV:propstat" += propstat + {
                "DAV:status": msg,
            };
        }
        if (ps_attr) {
            res."^attributes^" += ps_attr;
        }

        return res;
    }

    #! Returns a status message for the given HTTP response code
    /** @throw RESPONSE-ERROR the code is unknown
    */
    private string getStatusMessage(softstring http_code) {
        *string msg = HttpCodes{http_code};
        if (!msg) {
            throw "RESPONSE-ERROR", sprintf("no response for code %y", http_code);
        }
        return sprintf("HTTP/1.1 %s %s", http_code, msg);
    }

    #! Handles a WebDavHandler OPTIONS request
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return a 200 response with headers indicating WebDavHandler support

        @note this base class method calls handleOptionsImpl() to process the request
    */
    hash<HttpResponseInfo> handleOptions(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleOptionsImpl(cx, hdr, body);
    }

    #! Handles HTTP GET requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request

        @note this base class method calls handleGetImpl() to process the request
    */
    hash<HttpResponseInfo> handleGet(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleGetImpl(cx, hdr, body);
    }

    #! Handles HTTP HEAD requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request

        @note this base class method calls handleHeadImpl() to process the request
    */
    hash<HttpResponseInfo> handleHead(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleHeadImpl(cx, hdr, body);
    }

    #! Handles HTTP POST requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request

        @note this base class method calls handlePostImpl() to process the request
    */
    hash<HttpResponseInfo> handlePost(hash<auto> cx, hash<auto> hdr, *data body) {
        return handlePostImpl(cx, hdr, body);
    }

    #! Handles HTTP PUT requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request

        @note this base class method calls handlePutImpl() to process the request
    */
    hash<HttpResponseInfo> handlePut(hash<auto> cx, hash<auto> hdr, *data body) {
        return handlePutImpl(cx, hdr, body);
    }

    #! Handles HTTP DELETE requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request

        @note this base class method calls handleDeleteImpl() to process the request
    */
    hash<HttpResponseInfo> handleDelete(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleDeleteImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler COPY requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleCopyImpl() to process the request
    */
    hash<HttpResponseInfo> handleCopy(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleCopyImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler MOVE requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleMoveImpl() to process the request
    */
    hash<HttpResponseInfo> handleMove(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleMoveImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler LOCK requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleLockImpl() to process the request
    */
    hash<HttpResponseInfo> handleLock(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleLockImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler UNLOCK requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleUnlockImpl() to process the request
    */
    hash<HttpResponseInfo> handleUnlock(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleUnlockImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler MKCOL requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleMkcolImpl() to process the request
    */
    hash<HttpResponseInfo> handleMkcol(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleMkcolImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler PROPFIND requests for WebDavHandler resources; reetrieves properties from WebDavHandler resources
    /**
        @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handlePropfindImpl() to process the request
    */
    hash<HttpResponseInfo> handlePropfind(hash<auto> cx, hash<auto> hdr, *data body) {
        return handlePropfindImpl(cx, hdr, body);
    }

    #! Handles WebDavHandler PROPPATCH requests for WebDavHandler resources; sets or removes properties on WebDavHandler resources
    /**
        @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request

        @note this base class method calls handleProppatchImpl() to process the request
    */
    hash<HttpResponseInfo> handleProppatch(hash<auto> cx, hash<auto> hdr, *data body) {
        # parse the mandatory XML body
        hash<auto> request_xml;
        # action list
        list<hash<PropPatchActionInfo>> actions;

        # body is already buffered by the async HttpServer framework

        if (exists body) {
            try {
                request_xml = getXml(body);
            } catch (hash<ExceptionInfo> ex) {
                return response(400, "%s: %s", ex.err, ex.desc);
            }

            if (!request_xml.hasKey("DAV:propertyupdate")) {
                return response(400, "XML body does not contain the \"propertyupdate\" element");
            }

            # process actions
            foreach hash<auto> i in (request_xml."DAV:propertyupdate".pairIterator()) {
                switch (i.key) {
                    case /^DAV:set(\^[0-9]+)?$/: {
                        foreach hash<auto> elem in (i.value) {
                            foreach hash<auto> pi in (elem."DAV:prop".pairIterator()) {
                                string ns;
                                if (*string pfx = (pi.key =~ x/^([a-z0-9_]+:)/i)[0]) {
                                    *string nsv = nsinfo.nsmap{pfx};
                                    if (!exists nsv) {
                                        return response(400, "property %y references unknown namespace prefix %y\n", pi.key, pfx);
                                    }

                                    ns = nsv;
                                    splice pi.key, 0, pfx.length();
                                } else {
                                    ns = (remove pi.value."^attributes^").xmlns ?? DavNs;
                                }

                                auto value = pi.value."^value^" ?? pi.value;
                                if (value.typeCode() == NT_HASH && value.firstValue()."^attributes^") {
                                    value{value.firstKey()} = value.firstValue() - "^attributes^";
                                }

                                actions += <PropPatchActionInfo>{
                                    "action": PPA_Set,
                                    "ns": ns,
                                    "prop": pi.key,
                                    "val": value,
                                };
                            }
                        }
                        break;
                    }

                    case /^DAV:remove(\^[0-9]+)?$/: {
                        foreach hash<auto> elem in (i.value) {
                            foreach hash<auto> pi in (elem."DAV:prop".pairIterator()) {
                                string ns;
                                if (*string pfx = (pi.key =~ x/^([a-z0-9_]+:)/i)[0]) {
                                    *string nsv = nsinfo.nsmap{pfx};
                                    if (!exists nsv) {
                                        return response(400, "property %y references unknown namespace prefix %y", pi.key, pfx);
                                    }

                                    ns = nsv;
                                    splice pi.key, 0, pfx.length();
                                } else {
                                    ns = (remove pi.value."^attributes^").xmlns ?? DavNs;
                                }

                                actions += <PropPatchActionInfo>{
                                    "action": PPA_Remove,
                                    "ns": ns,
                                    "prop": pi.key,
                                };
                            }
                        }
                        break;
                    }

                    case /^\^DAV:attributes/:
                        break;

                    default:
                        return response(400, "\"propertyupdate\" element has unknown key %y", i.key);
                }
            }
        }

        # do the implementation-specific updates
        string href;
        *hash<string, hash<string, hash<string, bool>>> status_map;
        try {
            status_map = handleProppatchImpl(\href, cx, hdr, request_xml, actions);
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "WEBDAVHANDLER-ERROR") {
                return response(ex.arg ?? 500, "%s", ex.desc);
            }
            rethrow;
        }

        hash<auto> resp;
        resp."DAV:multistatus"."DAV:response" = propStatXmlHash(href, status_map);
        resp."DAV:multistatus"."^attributes^" = {"xmlns:DAV": "DAV:"};

        string xml = make_xml(resp);
        #string xml = make_xml(resp, XGF_ADD_FORMATTING);

        return <HttpResponseInfo>{
            "code": 207,
            "hdr": {"Content-Type": MimeTypeXml + "; charset=UTF-8"},
            "body": xml,
        };
    }

    #! This method is called with informational log messages
    /** 
    */
    logInfo(string fmt) {
        logger.logArgs(LoggerLevel::INFO, fmt, argv);
    }

    #! This method is called with error log messages
    /** 
    */
    logError(string fmt) {
        logger.logArgs(LoggerLevel::ERROR, fmt, argv);
    }

    #! This method is called with debug log messages
    /** 
    */
    logDebug(string fmt) {
        logger.logArgs(LoggerLevel::DEBUG, fmt, argv);
    }

    #! Parse incoming XML and handle namespaces
    private hash<auto> getXml(string body) {
        nsinfo = hash<NsInfo>{};
        hash<auto> rv = parse_xml(body, XPF_PRESERVE_ORDER);
        return fixDavPrefixes("DAV:", rv);
    }

    #! Handles an HTTP/WebDavHandler OPTIONS request
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return a 200 response with headers indicating WebDavHandler support
    */
    private hash<HttpResponseInfo> handleOptionsImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        return <HttpResponseInfo>{
            "code" : 200,
            "hdr": {
                "DAV": "1,2",
                "Depth": "0",
                "Allow": AllowHeaderValue,
            },
        };
    }

    #! Handles HTTP GET requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private abstract hash<HttpResponseInfo> handleGetImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles HTTP HEAD requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private abstract hash<HttpResponseInfo> handleHeadImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles HTTP POST requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private abstract hash<HttpResponseInfo> handlePostImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles HTTP PUT requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private abstract hash<HttpResponseInfo> handlePutImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles HTTP DELETE requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private abstract hash<HttpResponseInfo> handleDeleteImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler COPY requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handleCopyImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler MOVE requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handleMoveImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler LOCK requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handleLockImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler UNLOCK requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handleUnlockImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler MKCOL requests for WebDavHandler resources
    /**  @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handleMkcolImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Handles WebDavHandler PROPFIND requests for WebDavHandler resources; reetrieves properties from WebDavHandler resources
    /**
        @param cx call context hash; this hash will have the following keys:
        - \c header-info: a hash of information about the request header with the following keys:
          - \c accept-charset: this key will be set to an appropriate value from any \c "Accept-Charset" header; if
            any of \c "*", \c "utf8", or \c "utf-8" are present, then this will be set to \c "utf8", otherwise it will
            be set to the first requested character encoding in the list
          - \c accept-encoding: a hash where keys are values from any \c "Accept-Encoding" header and the values are
            @ref True
          - \c body-content-type: this is the \c "Content-Type" header without any charset declaration
          - \c charset: if there is a charset declaration in the \c "Content-Type" header, the value is returned in
            this key
          - \c client-cert: if the server is configured to capture remote client certificates, and the client supplied
            a certificate, this key will be populated with the @ref Qore::SSLCertificate "SSLCertificate" for the client
          - \c close: set to @ref True "True" if the connection should be closed after responding,
            @ref False "False" if not (as derived from the request header)
          - \c headers-raw: a hash of raw request headers without any case conversions or other processing
          - \c request-uri: gives the request URI in an HTTP request
        - \c socket: the bind address used to bind the listener (\c "socket-info" provides more detailed information)
        - \c socket-info: a hash of socket information for the listening socket (as returned by
          @ref Qore::Socket::getSocketInfo())
        - \c peer-info: a hash of socket information for the remote socket (as returned by @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the WebDavHandler request
    */
    private abstract hash<HttpResponseInfo> handlePropfindImpl(hash<auto> cx, hash<auto> hdr, *data body);

    #! Internal method for handling PROPPATCH requests
    /** @param href the href for the response
        @param cx the HTTP call context
        @param hdr as hash HTTP headers
        @param request_xml the parsed XML in the request
        @param actions a list of set and remove actions to execute on the given properties

        @return a status map of HTTP code -> namespace -> property -> True

        @throw WEBDAVHANDLER-ERROR an error occured
    */
    private abstract *hash<string, hash<string, hash<string, bool>>> handleProppatchImpl(reference<string> href,
            hash<auto> cx, hash<auto> hdr, *hash<auto> request_xml, *list<hash<PropPatchActionInfo>> actions);

    private:internal *hash<auto> fixDavPrefixes(string ns, hash<auto> h, *string pfx) {
        # process namespaces
        foreach hash<auto> i in (h."^attributes^".pairIterator()) {
            *string xmlns_pfx = (i.key =~ x/^xmlns:(.+)$/)[0];
            if (!exists xmlns_pfx) {
                continue;
            }
            xmlns_pfx += ":";
            nsinfo.nsmap{xmlns_pfx} = i.value;
            nsinfo.nsrmap{i.value} = xmlns_pfx;
        }

        *string nns = h."^attributes^".xmlns;
        if (nns) {
            if (!pfx) {
                pfx = getNsPrefix(nns);
            }
            nsinfo.nsmap{pfx} = nns;
            nsinfo.nsrmap{nns} = pfx;
        }

        hash<auto> rv;
        foreach hash<auto> i in (h.pairIterator()) {
            if (i.key == "^attributes^") {
                continue;
            } else if (i.key =~ /\^value/) {
                rv{i.key} = i.value;
                continue;
            }
            *string nsa = (i.key =~ x/^([a-z0-9_]+:)/i)[0];

            if (!nsa) {
                *string n_nns = i.value."^attributes^".xmlns ?? nns;
                if (exists n_nns && n_nns != DavNs) {
                    nsa = getNsPrefix(n_nns);
                    i.key = nsa + i.key;
                }
            }

            foreach auto val in (i.value ?? {}) {
                *string n_nsa = nsa;
                string key = i.key;
                if (!n_nsa) {
                    *string n_nns = val."^attributes^".xmlns ?? nns;
                    if (exists n_nns && n_nns != DavNs) {
                        n_nsa = getNsPrefix(n_nns);
                        key = n_nsa + key;
                    }
                }

                auto rval = fixDavPrefixes(n_nsa ?? ns, val, n_nsa);
                string use_key = getKey(key, n_nsa);

                combineValue(\rv{use_key}, rval);
            }
        }
        return rv;
    }

    #! Combines values recursively
    static combineValue(reference<auto> h, auto v) {
        if (v.typeCode() == NT_HASH && v.size() == 1 && v.hasKey("^value^")) {
            v = v."^value^";
        }

        if (h.typeCode() == NT_HASH && v.typeCode() == NT_HASH) {
            map AbstractWebDavHandler::combineValue(\h{$1.key}, $1.value), v.pairIterator();
        } else {
            h = v;
        }
    }

    #! Returns a new namespace prefix
    private:internal string getNsPrefix(string ns) {
        *string nsa = nsinfo.nsrmap{ns};
        if (!nsa) {
            int j = 0;
            do {
                nsa = "ns" + ++j + ":";
            } while (exists nsinfo.nsmap{nsa});

            nsinfo.nsmap{nsa} = ns;
            nsinfo.nsrmap{ns} = nsa;
        }

        return nsa;
    }

    private:internal string getKey(string key, *string nsa) {
        if (nsa && (nsinfo.nsmap{nsa} == DavNs)) {
            return DavNs + key[nsa.length()..];
        }

        return !nsa ? (DavNs + key) : key;
    }

    private:internal list<auto> fixDavPrefixes(string ns, list<auto> l, *string pfx) {
        return map fixDavPrefixes(ns, $1, pfx), l;
    }

    private:internal auto fixDavPrefixes(string ns, auto v, *string pfx) {
        return v;
    }
}
}

# unexperted namespace
namespace Priv {
# for namespace handling while parsing
hashdecl NsInfo {
    # map of namespace abbreviations to namespace URIs
    hash<string, string> nsmap = {
        DavNs: DavNs,
    };
    # reverse of nsmap
    hash<string, string> nsrmap = {
        DavNs: DavNs,
    };
}

thread_local hash<NsInfo> nsinfo;
}
