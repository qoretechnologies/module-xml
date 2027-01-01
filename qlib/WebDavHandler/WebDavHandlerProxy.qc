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

public namespace WebDavHandler {

#! What a proxy keeps in the request context of a request for its child
/** The changes that the child made to the request before it serves it, which no other code gets, and the proof that the
    child authenticated the request.  It is an object, so the request filter gives it to no handler that gets its
    requests filtered; a proxy gives it back to a child that is a proxy of trusted code itself.
*/
class WebDavProxyRequest {
    private:internal {
        #! the child that serves the request
        AbstractWebDavHandler child;

        #! the path that the child was chosen for
        string path;

        #! the changes of the header fields
        hash<auto> hdr_changes;

        #! the changes of the request context
        hash<auto> cx_changes;

        #! if the child authenticated the request
        bool authenticated = False;

        #! what is withheld from a child of a restricted %Program; see authenticateRestrictedRequest()
        *hash<auto> withheld;
    }

    constructor(AbstractWebDavHandler child, string raw_path) {
        self.child = child;
        path = WebDavProxyRequest::getPath(raw_path);
    }

    #! Returns @ref True if the request is the one of this path for this child
    bool isFor(AbstractWebDavHandler child, string raw_path) {
        return self.child === child && path === WebDavProxyRequest::getPath(raw_path);
    }

    #! Records what the child changed in the request that it got
    addChanges(hash<auto> hdr, hash<auto> new_hdr, hash<auto> cx, hash<auto> new_cx, *softlist<string> ignore) {
        hdr_changes = WebDavProxyRequest::getChanges(hdr, new_hdr, hdr_changes);
        cx_changes = WebDavProxyRequest::getChanges(cx - ignore, new_cx - ignore, cx_changes);
    }

    setAuthenticated(*hash<auto> withheld) {
        authenticated = True;
        self.withheld = withheld;
    }

    bool isAuthenticated() {
        return authenticated;
    }

    *hash<auto> getWithheld() {
        return withheld;
    }

    #! Returns the values that the child set in the request context
    hash<auto> getValues() {
        return cx_changes.set ?? {};
    }

    #! Returns the header fields with the changes of the child
    hash<auto> getHeaders(hash<auto> hdr) {
        return (hdr - hdr_changes.removed) + hdr_changes.set;
    }

    #! Returns the request context with the changes of the child
    hash<auto> getContext(hash<auto> cx) {
        return (cx - cx_changes.removed) + cx_changes.set;
    }

    #! Returns the path without the query: the request filter can remove parameters of the query
    private:internal static string getPath(string raw_path) {
        return (raw_path =~ x/^([^?]*)/)[0] ?? "";
    }

    #! Returns the changes between two hashes, after earlier changes
    private:internal static hash<auto> getChanges(hash<auto> before, hash<auto> after, *hash<auto> earlier) {
        hash<auto> set = map {$1: after{$1}}, keys after, !before.hasKey($1) || after{$1} !== before{$1};
        list<string> removed = select keys before, !after.hasKey($1);
        return {
            "set": ((earlier.set ?? {}) - removed) + set,
            "removed": (select (earlier.removed ?? ()), !after.hasKey($1)) + removed,
        };
    }
}

#! Routes WebDAV requests to child handlers and provides a virtual root collection
/** Uses DummyWebDavHandler's concrete defaults for operations not handled by the proxy.

    Each child must use its complete public mount path as its virtual base,
    including this proxy's base path. Requests and Destination headers retain
    their public URLs so child listings and COPY/MOVE destinations agree.

    @par Example:
    @code{.py}
    FsWebDavHandler files("/srv/documents", NOTHING, "/dav/files");
    WebDavHandlerProxy proxy({"files": files}, "/dav");
    @endcode

    @par Authentication
    A request for a child is authenticated by the authenticator of the proxy, if it has one, and then by that of the
    child, if it has one: both have to accept it.  The child gets the values that its own authenticator sets in the
    request context, such as \c user.  A path that belongs to no child is only authenticated by the proxy.  The
    \c checkAuth() method of a subclass of the proxy is called after both; it gets no \c user that a child of a
    restricted %Program set.

    The \c preprocessRequest() method of the child is called when the server calls that of the proxy, before the
    authentication, and a response that it returns ends the request.  What it changes in the request is for the child
    only.

    @par COPY and MOVE
    A resource can be copied or moved only within the same child; a \c Destination that belongs to another child or to
    none is refused with status 502.

    @par Children of Restricted Programs
    The proxy hands a request on in the same way as the server does.  A child whose class is of a restricted %Program
    gets the request without its credentials, the server's objects and the state of the proxy (see
    @ref httpserverutil_request_credentials).  A credential header field for which a handler can ask with
    \c setRequestCredentialHeaders() is given to such a child only if the proxy and the child both asked for it.  This
    is also so while the child checks a request itself.  Only an authenticator of trusted code that such a child has
    gets the credentials of the request, without the header fields and query parameters that only the authenticator of
    the proxy declares as its own.
    The body of a request for such a child is read by the server and given to it as a whole.
*/
public class WebDavHandlerProxy inherits DummyWebDavHandler {
    private {
        hash<string, AbstractWebDavHandler> m_ifaces;
    }

    private:internal {
        #! the key of the request context for the WebDavProxyRequest object of the request
        const RequestKey = "webdav-proxy-request";

        #! the keys of the request context that no child changes, as in the HTTP server for a handler
        const ServerKeys = ("header-info", "id", "listener", "listener-id", "logger", "persistent_session_attempt",
            "session_token", "sock_key", "socket", "socket-info", "peer", "peer-info", "peer-info-future",
            "client-cert", "ssl", "handler_name", "uctx");

        #! the keys of the request context that a child of a restricted %Program gets or its authenticator needs
        const ChildKeys = select (HttpServer::AbstractStreamRequest::ContextKeys
            + HttpServer::AbstractStreamRequest::ServerContextKeys),
            !inlist($1, HttpServer::AbstractStreamRequest::HandlerStateKeys);
    }

    #! Creates the object with an empty logger and an in-memory property handler
    /** @param interfaces the WebDAV handlers to proxy
    */
    constructor(hash<string, AbstractWebDavHandler> interfaces) {
        m_ifaces = interfaces;
        AbstractHttpRequestHandler::setHostsCode(\WebDavHandlerProxy::checkSessionOwners(),
            \WebDavHandlerProxy::getHostedObjectsOf());
    }

    #! Creates the object with the given argument and an in-memory property handler
    /** @param interfaces the WebDAV handlers to proxy
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is given as text, not percent-encoded
    */
    constructor(hash<string, AbstractWebDavHandler> interfaces, string virtual_relative_path_base)
            : DummyWebDavHandler(virtual_relative_path_base) {
        m_ifaces = interfaces;
        AbstractHttpRequestHandler::setHostsCode(\WebDavHandlerProxy::checkSessionOwners(),
            \WebDavHandlerProxy::getHostedObjectsOf());
    }

    #! Creates the object with the given arguments
    /** @param interfaces the WebDAV handlers to proxy
        @param logger the logger
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is given as text, not percent-encoded
    */
    constructor(hash<string, AbstractWebDavHandler> interfaces, Logger logger,
            string virtual_relative_path_base = "/")
                : DummyWebDavHandler(logger, new InMemoryWebDavPropertyHandler(), virtual_relative_path_base) {
        m_ifaces = interfaces;
        AbstractHttpRequestHandler::setHostsCode(\WebDavHandlerProxy::checkSessionOwners(),
            \WebDavHandlerProxy::getHostedObjectsOf());
    }

    #! Calls the method of the child on the path of the request
    /** @param listener the listener
        @param hdr the request headers
        @param cx the request context

        @return the response of the child, if it ends the request

        @since %WebDavHandler 1.4
    */
    *hash<HttpResponseInfo> preprocessRequest(HttpServer::HttpListenerInterface listener, reference<hash<auto>> hdr,
            reference<hash<auto>> cx) {
        if (*hash<HttpResponseInfo> rv = DummyWebDavHandler::preprocessRequest(listener, \hdr, \cx)) {
            return rv;
        }
        if (*string name = getChildName(cx.raw_path)) {
            return preprocessForChild(m_ifaces{name}, listener, hdr, \cx);
        }
    }

    #! Authenticates the request for the proxy and then for the child on its path
    /** @param listener the listener
        @param hdr the request headers
        @param cx the request context

        @return the response of a failed authentication; no value if the request can be processed

        @since %WebDavHandler 1.4
    */
    *hash<HttpResponseInfo> authenticateRequest(HttpServer::HttpListenerInterface listener, hash<auto> hdr,
            reference<hash<auto>> cx) {
        hash<auto> before = cx;
        if (*hash<HttpResponseInfo> rv = DummyWebDavHandler::authenticateRequest(listener, hdr, \cx)) {
            return rv;
        }
        *string name = getChildName(cx.raw_path);
        if (!exists name) {
            return;
        }
        AbstractWebDavHandler child = m_ifaces{name};
        # a subclass can have its own preprocessRequest()
        if (!exists getRequestOf(child, cx)) {
            if (*hash<HttpResponseInfo> rv = preprocessForChild(child, listener, hdr, \cx)) {
                return rv;
            }
        }
        WebDavProxyRequest request = getRequestOf(child, cx);
        *hash<auto> withheld;
        if (child.handlerClassIsRestricted()) {
            hash<HttpServer::HttpFilteredRequestInfo> given = getRequestForRestricted(child,
                withoutOwnValues(before, cx), hdr);
            given.cx = request.getContext(given.cx);
            given.hdr = request.getHeaders(given.hdr);
            hash<auto> child_cx = given.cx;
            if (*hash<HttpResponseInfo> rv = child.authenticateRestrictedRequest(listener, given.hdr, \child_cx,
                    \withheld)) {
                return rv;
            }
            request.addChanges({}, {}, given.cx, child_cx, ServerKeys);
        } else {
            hash<auto> given = request.getContext(cx - RequestKey);
            hash<auto> child_cx = given;
            if (*hash<HttpResponseInfo> rv = child.authenticateRequest(listener, request.getHeaders(hdr),
                    \child_cx)) {
                return rv;
            }
            request.addChanges({}, {}, given, child_cx, ServerKeys);
            # the user of the request for the server, if the proxy itself has none; never one that restricted code set
            if (!cx.user.val() && child_cx.user.val()) {
                cx.user = child_cx.user;
            }
        }
        request.setAuthenticated(withheld);
    }

    #! Calls preprocessRequest() of the child, and keeps what it changes for the child
    private:internal *hash<HttpResponseInfo> preprocessForChild(AbstractWebDavHandler child,
            HttpServer::HttpListenerInterface listener, hash<auto> hdr, reference<hash<auto>> cx) {
        remove cx{RequestKey};
        WebDavProxyRequest request(child, cx.raw_path);
        hash<HttpServer::HttpFilteredRequestInfo> given = <HttpServer::HttpFilteredRequestInfo>{
            "cx": cx,
            "hdr": hdr,
        };
        list<string> ignore = ServerKeys;
        if (child.handlerClassIsRestricted()) {
            given = getRequestForRestricted(child, cx, hdr);
            given = child.withholdCredentialsForDispatch(given.cx, given.hdr);
            # it is decided with the path which request it is
            ignore += "raw_path";
        }
        hash<auto> child_hdr = given.hdr;
        hash<auto> child_cx = given.cx;
        if (*hash<HttpResponseInfo> rv = child.preprocessRequest(listener, \child_hdr, \child_cx)) {
            return rv;
        }
        request.addChanges(given.hdr, child_hdr, given.cx, child_cx, ignore);
        cx{RequestKey} = request;
    }

    #! Returns the object with the changes of the child for the request, if there is one
    private:internal *WebDavProxyRequest getRequestOf(AbstractWebDavHandler child, hash<auto> cx) {
        auto request = cx{RequestKey};
        if (request instanceof WebDavProxyRequest && request.isFor(child, cx.raw_path)) {
            return request;
        }
    }

    #! Returns the request for a child of a restricted %Program, before the child withholds anything itself
    /** Without the state of the proxy.  An authenticator of trusted code that the child has needs the credentials of
        the request; all other code gets the request as the filter of the proxy gives it
    */
    private:internal hash<HttpServer::HttpFilteredRequestInfo> getRequestForRestricted(AbstractWebDavHandler child,
            hash<auto> cx, hash<auto> hdr) {
        hash<HttpServer::HttpFilteredRequestInfo> filtered = withholdRequestCredentials(cx, hdr);
        # a deleted authenticator is refused when the child authenticates the request
        *AbstractAuthenticator authenticator = child.getAuthenticator();
        if (!authenticator || authenticator instanceof PermissiveAuthenticator
                || AbstractHttpRequestHandler::objectIsRestricted(authenticator)) {
            return filtered;
        }
        # the filtered request, with the fields that the filter left out as a whole and that not only the
        # authenticator of the proxy declares
        hash<HttpServer::HttpFilteredRequestInfo> rv = filtered;
        rv.cx = cx{ChildKeys} + filtered.cx;
        hash<string, bool> own = (map {$1: True}, child.getPlatformDeclaredHeaders()) ?? {};
        hash<string, bool> names = (map {$1: True}, getPlatformDeclaredHeaders(), !own{$1}) ?? {};
        rv.hdr = WebDavHandlerProxy::withFields(filtered.hdr, hdr, names);
        foreach string key in ("hdr", "trailers") {
            if (cx{key}.typeCode() == NT_HASH) {
                rv.cx{key} = WebDavHandlerProxy::withFields(rv.cx{key}, cx{key}, names);
            }
        }
        if (cx.url.typeCode() == NT_HASH) {
            rv.cx.url = WebDavHandlerProxy::withFields(rv.cx.url, cx.url, {});
        }
        if (cx."header-info"."headers-raw".typeCode() == NT_HASH) {
            rv.cx."header-info"."headers-raw" = WebDavHandlerProxy::withFields(
                rv.cx."header-info"."headers-raw", cx."header-info"."headers-raw", names);
        }
        # a query that can't be decoded was left out as a whole, here or in a header field with a URI ("Referer",
        # "Destination" or "Content-Location"); the paths then stay as the filter gives them
        if (inlist("query", filtered.withheld)) {
            return rv;
        }
        # the filter gives the names of the parameters that it removed from the query
        own = (map {$1.lwr(): True}, authenticator.getPlatformCredentialQueryParams()) ?? {};
        list<string> params = (map $1.substr(6), filtered.withheld,
            $1 =~ /^query:/ && !own{$1.substr(6).lwr()}) ?? ();
        code clean = string sub (string path) {
            return params ? HttpServer::AbstractStreamRequest::removeQueryParameters(path, params, cx.raw_path) : path;
        };
        rv.hdr = WebDavHandlerProxy::withPaths(rv.hdr, hdr, ("path", "method_path"), clean);
        if (rv.cx.hdr.typeCode() == NT_HASH) {
            rv.cx.hdr = WebDavHandlerProxy::withPaths(rv.cx.hdr, cx.hdr, ("path", "method_path"), clean);
        }
        rv.cx = WebDavHandlerProxy::withPaths(rv.cx, cx, ("orig_path", "raw_path"), clean);
        if (rv.cx.url.typeCode() == NT_HASH) {
            rv.cx.url = WebDavHandlerProxy::withPaths(rv.cx.url, cx.url, "path", clean);
        }
        if (params) {
            # the request line as it was received
            remove rv.cx."header-info"."request-uri";
        } else if (exists cx."header-info"."request-uri") {
            rv.cx."header-info"."request-uri" = cx."header-info"."request-uri";
        }
        return rv;
    }

    #! Returns filtered header fields with the fields of the request that are missing in them
    /** Also in the hash of the fields as received; a field with one of the given lower-case names stays missing
    */
    private:internal static hash<auto> withFields(*hash<auto> filtered, hash<auto> hdr, hash<string, bool> names) {
        hash<auto> rv = {};
        foreach hash<auto> i in (hdr.pairIterator()) {
            if (filtered.hasKey(i.key)) {
                rv{i.key} = i.key == "headers" && i.value.typeCode() == NT_HASH
                    ? WebDavHandlerProxy::withFields(filtered.headers, i.value, names)
                    : filtered{i.key};
            } else if (!names{i.key.lwr()}) {
                rv{i.key} = i.value;
            }
        }
        return rv;
    }

    #! Returns the hash with the paths of the given keys in the request as the code returns them
    private:internal static hash<auto> withPaths(hash<auto> h, hash<auto> raw, softlist<string> paths, code clean) {
        map h{$1} = clean(raw{$1}), paths, raw{$1}.typeCode() == NT_STRING;
        return h;
    }

    #! Returns the context without the values of the authenticator of the proxy that no other code gets
    private:internal hash<auto> withoutOwnValues(hash<auto> before, hash<auto> cx) {
        hash<string, bool> given = map {$1: True}, HttpServer::AbstractStreamRequest::ContextKeys;
        foreach string key in (keys cx) {
            if (given{key} || (before.hasKey(key) && cx{key} === before{key})) {
                continue;
            }
            if (before.hasKey(key)) {
                cx{key} = before{key};
            } else {
                remove cx{key};
            }
        }
        return cx;
    }

    #! Returns @ref True if a request must be authenticated for the child before the child serves it
    /** A proxy asks this for its own children
    */
    private:internal static bool needsAuthentication(AbstractWebDavHandler child) {
        # a deleted authenticator is no value, but not "nothing"
        return exists child.getAuthenticator()
            || (!WebDavHandlerProxy::isProxyItself(child) && child.overridesRequestAuthentication());
    }

    #! Returns @ref True if the class of the handler is this one, not a subclass or another one of this name
    private:internal static bool isProxyItself(AbstractWebDavHandler handler) {
%ifdef NO_REFLECTION
        return False;
%else
        return Reflection::Class::getClass(handler).isEqual(
            Reflection::Class::forName("WebDavHandler::WebDavHandlerProxy"));
%endif
    }

    #! Returns @ref False for a request that a child of a restricted %Program serves
    /** Such a child gets nothing with which it could read the body itself, so the server reads the body

        @param cx the request context
        @param hdr the request headers

        @return @ref True if the framework should deliver the body as a stream

        @since %WebDavHandler 1.4
    */
    bool wantsBodyStreaming(hash<auto> cx, hash<auto> hdr) {
        return DummyWebDavHandler::wantsBodyStreaming(cx, hdr) && !filtersPath(cx.raw_path);
    }

    #! Returns @ref True if this proxy, or one below it on the path, filters the request for its child
    private:internal bool filtersPath(string raw_path) {
        *string name = getChildName(raw_path);
        if (!exists name) {
            return False;
        }
        AbstractWebDavHandler child = m_ifaces{name};
        return filtersRequestsFor(child) || (WebDavHandlerProxy::isTrustedProxy(child)
            && cast<WebDavHandlerProxy>(child).filtersPath(raw_path));
    }

    #! Returns @ref True for a proxy whose class is not of a restricted %Program
    private:internal static bool isTrustedProxy(AbstractWebDavHandler handler) {
        return handler instanceof WebDavHandlerProxy && !handler.handlerClassIsRestricted();
    }

    #! Returns the name of the child that serves a path, if any
    private:internal *string getChildName(string raw_path) {
        string path;
        try {
            path = getRelativePath(raw_path);
        } catch (hash<ExceptionInfo> ex) {
            # no child serves such a path; handleRequest() refuses it
            if (ex.err == "WEBDAVHANDLER-PATH-ERROR") {
                return;
            }
            rethrow;
        }
        path =~ s/^\/+//;
        *string name = path.split("/")[0];
        return exists name && m_ifaces.hasKey(name) ? name : NOTHING;
    }

    #! Returns the child that serves a path and, for a child that is a proxy itself, the handlers below it
    /** No code of a restricted %Program is called: the children of such a proxy are its own matter
    */
    private:internal list<AbstractWebDavHandler> getPathHandlers(string raw_path) {
        *string name = getChildName(raw_path);
        if (!exists name) {
            return ();
        }
        AbstractWebDavHandler child = m_ifaces{name};
        list<AbstractWebDavHandler> rv = (child,);
        if (WebDavHandlerProxy::isTrustedProxy(child)) {
            rv += cast<WebDavHandlerProxy>(child).getPathHandlers(raw_path);
        }
        return rv;
    }

    #! Returns the children and, for each child that is a proxy itself, the handlers below it
    private:internal list<object> getHostedHandlers() {
        list<object> rv = ();
        foreach AbstractWebDavHandler child in (m_ifaces.iterator()) {
            rv += child;
            if (WebDavHandlerProxy::isTrustedProxy(child)) {
                rv += cast<WebDavHandlerProxy>(child).getHostedHandlers();
            }
        }
        return rv;
    }

    #! Returns the objects whose code the handler runs; see AbstractHttpRequestHandler::setHostsCode()
    private:internal static list<object> getHostedObjectsOf(object handler) {
        return cast<WebDavHandlerProxy>(handler).getHostedHandlers();
    }

    #! Returns @ref True if the children on the path of a request are of the owners of a persistent session
    /** See AbstractHttpRequestHandler::setHostsCode()
    */
    private:internal static bool checkSessionOwners(object handler, hash<auto> cx, string key) {
        return AbstractHttpRequestHandler::sessionCodeMatches(handler,
            cast<WebDavHandlerProxy>(handler).getPathHandlers(cx.raw_path), key);
    }

    #! Hands the request to the child on its path; returns no value if there is none
    private *hash<HttpResponseInfo> handleChildRaw(hash<auto> cx, hash<auto> hdr, *data body) {
        *string name = getChildName(cx.raw_path);
        if (!exists name) {
            return;
        }
        # before any code of the child runs
        if (!AbstractHttpRequestHandler::allowSessionCode(self, getPathHandlers(cx.raw_path), True)) {
            return response(503, "the request was not executed; send it again on another connection");
        }
        AbstractWebDavHandler child = m_ifaces{name};
        # the child that authenticated the request serves it, and no other one
        *WebDavProxyRequest request = getRequestOf(child, cx);
        if (!(request && request.isAuthenticated()) && needsAuthentication(child)) {
            return response(500, "the request is refused: it was not authenticated for the collection %y", name);
        }
        remove cx{RequestKey};
        *hash<auto> withheld;
        hash<auto> values = {};
        if (request) {
            withheld = request.getWithheld();
            values = request.getValues();
            cx = request.getContext(cx);
            hdr = request.getHeaders(hdr);
        }
        if (DestMethods{hdr.method}) {
            if (getChildName(hdr.destination) !== name) {
                return response(502, "the destination is not in the collection %y of the source", name);
            }
        }
        if (filtersRequestsFor(child)) {
            # without what the options of the child withhold, then without what those of the proxy withhold; the child
            # gets what it set itself
            hash<HttpServer::HttpFilteredRequestInfo> filtered = child.withholdCredentialsForDispatch(cx, hdr,
                withheld);
            hash<auto> child_values = filtered.cx{keys values};
            filtered = withholdRequestCredentials(filtered.cx, filtered.hdr);
            cx = child_values + filtered.cx;
            hdr = filtered.hdr;
            # a proxy needs its own object, which the filter removes as any other one
            if (WebDavHandlerProxy::isTrustedProxy(child) && values.hasKey(RequestKey)) {
                cx{RequestKey} = values{RequestKey};
            }
        }
        # Child dispatch must derive its filesystem path and enforce its own
        # lock preconditions before invoking a method.
        return child.handleRequest(cx, hdr, body);
    }

    private hash<HttpResponseInfo> handleChild(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChildRaw(cx, hdr, body) ?? response(501, "Not Implemented");
    }

    /**
        GET

        Get a resource.
    */
    hash<HttpResponseInfo> handleGet(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        HEAD

        Same like GET but without sending a body.
    */
    hash<HttpResponseInfo> handleHead(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        POST

        Create new resource.
    */
    hash<HttpResponseInfo> handlePost(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        PUT

        Modify resource.
    */
    hash<HttpResponseInfo> handlePut(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        DELETE

        Delete a resource.
    */
    hash<HttpResponseInfo> handleDelete(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        COPY

        Copy a resource from one URI to another.
    */
    hash<HttpResponseInfo> handleCopy(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        MOVE

        Move a resource from one URI to another.
    */
    hash<HttpResponseInfo> handleMove(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        LOCK

        Put a lock on a resource. WebDavHandler supports both shared and exclusive locks.
    */
    hash<HttpResponseInfo> handleLock(hash<auto> cx, hash<auto> hdr, *data body) {
        return response(501, "Not Implemented");
    }

    /**
        UNLOCK

        Remove a lock from a resource.
    */
    hash<HttpResponseInfo> handleUnlock(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        MKCOL

        Create collections (aka a directory).
    */
    hash<HttpResponseInfo> handleMkcol(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }

    /**
        PROPFIND

        Retrieve properties, stored as XML, from a web resource. It is also
        overloaded to allow one to retrieve the collection structure (also
        known as directory hierarchy) of a remote system.
    */
    hash<HttpResponseInfo> handlePropfind(hash<auto> cx, hash<auto> hdr, *data body) {
        # handle children first
        *hash<HttpResponseInfo> ret = handleChildRaw(cx, hdr, body);
        if (ret) {
            return cast<hash<HttpResponseInfo>>(ret);
        }

        # then top level impl
        hash<auto> resp = {
            "DAV:multistatus" : {
                "^attributes^" : {"xmlns:DAV": "DAV:"},
                "DAV:response" : list(),
            },
        };

        HashIterator it(m_ifaces);
        while (it.next()) {
            hash<auto> props = {
                "displayname": it.getKey(),
                "size": 0,
            };
            string path = getHref(cx);
            path =~ s/\/+$//;
            path += "/" + encodePath(it.getKey());
            resp."DAV:multistatus"."DAV:response" += preparePropFindXmlResponse(path, path, True, props);
        }

        return <HttpResponseInfo>{
            "code": 207,
            "hdr": {"Content-Type": MimeTypeXml + "; charset=UTF-8"},
            "body": make_xml(resp),
        };
    }

    /**
        PROPPATCH

        Change and delete multiple properties on a resource in a single atomic act.
    */
    hash<HttpResponseInfo> handleProppatch(hash<auto> cx, hash<auto> hdr, *data body) {
        return handleChild(cx, hdr, body);
    }
} # class WebDavHandlerProxy
} # namespace WebDavHandler
