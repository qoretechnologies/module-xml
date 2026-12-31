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

#! What the authentication of a request for the child of a proxy gave
/** An object, so that the code of a restricted %Program never gets it in a request context
*/
class WebDavProxyAuthentication {
    private:internal {
        #! the child that authenticated the request
        AbstractWebDavHandler child;

        #! the path that the child was chosen for
        string raw_path;

        #! the values of the request context that the authentication of the child set
        hash<auto> values;

        #! what is withheld from a child of a restricted %Program; see authenticateRestrictedRequest()
        *hash<auto> changes;
    }

    constructor(AbstractWebDavHandler child, string raw_path, hash<auto> values, *hash<auto> changes) {
        self.child = child;
        self.raw_path = raw_path;
        self.values = values;
        self.changes = changes;
    }

    #! Returns @ref True if this child authenticated the request for this path
    bool isFor(AbstractWebDavHandler child, string raw_path) {
        return self.child === child && self.raw_path === raw_path;
    }

    hash<auto> getValues() {
        return values;
    }

    *hash<auto> getChanges() {
        return changes;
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
    \c checkAuth() method of a subclass of the proxy is called after both.

    @par COPY and MOVE
    A resource can be copied or moved only within the same child; a \c Destination that belongs to another child or to
    none is refused with status 502.

    @par Children of Restricted Programs
    The proxy hands a request on in the same way as the server does.  A child whose class is of a restricted %Program
    gets the request without its credentials, the server's objects and the state of the proxy (see
    @ref httpserverutil_request_credentials).  A credential header field for which a handler can ask with
    \c setRequestCredentialHeaders() is given to such a child only if the proxy and the child both asked for it.
    The body of a request for such a child is read by the server and given to it as a whole.
*/
public class WebDavHandlerProxy inherits DummyWebDavHandler {
    private {
        hash<string, AbstractWebDavHandler> m_ifaces;
    }

    private:internal {
        #! the key of the request context for the WebDavProxyAuthentication object of the request
        const AuthenticationKey = "webdav-proxy-authentication";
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
        stripped from requests internally when serving WebDavHandler resources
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
        stripped from requests internally when serving WebDavHandler resources
    */
    constructor(hash<string, AbstractWebDavHandler> interfaces, Logger logger,
            string virtual_relative_path_base = "/")
                : DummyWebDavHandler(logger, new InMemoryWebDavPropertyHandler(), virtual_relative_path_base) {
        m_ifaces = interfaces;
        AbstractHttpRequestHandler::setHostsCode(\WebDavHandlerProxy::checkSessionOwners(),
            \WebDavHandlerProxy::getHostedObjectsOf());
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
        *hash<auto> changes;
        hash<auto> child_cx = cx;
        *hash<HttpResponseInfo> rv;
        if (child.handlerClassIsRestricted()) {
            # as in the server: without what the authenticator of the proxy set for the code of the proxy
            child_cx = withoutOwnValues(before, cx);
            before = child_cx;
            rv = child.authenticateRestrictedRequest(listener, hdr, \child_cx, \changes);
        } else {
            before = cx;
            rv = child.authenticateRequest(listener, hdr, \child_cx);
        }
        if (rv) {
            return rv;
        }
        hash<auto> values = map {$1: child_cx{$1}}, keys child_cx, !before.hasKey($1) || child_cx{$1} !== before{$1};
        # the user of the request for the server, if the proxy itself has none
        if (values.user.val() && !cx.user.val()) {
            cx.user = values.user;
        }
        cx{AuthenticationKey} = new WebDavProxyAuthentication(child, cx.raw_path, values, changes);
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
            || (get_class_name(child) != "WebDavHandlerProxy" && child.overridesRequestAuthentication());
    }

    #! Returns @ref False for a request that a child of a restricted %Program serves
    /** Such a child gets nothing with which it could read the body itself, so the server reads the body

        @param cx the request context
        @param hdr the request headers

        @return @ref True if the framework should deliver the body as a stream

        @since %WebDavHandler 1.4
    */
    bool wantsBodyStreaming(hash<auto> cx, hash<auto> hdr) {
        if (!DummyWebDavHandler::wantsBodyStreaming(cx, hdr)) {
            return False;
        }
        foreach AbstractWebDavHandler child in (getPathHandlers(cx.raw_path)) {
            if (filtersRequestsFor(child)) {
                return False;
            }
        }
        return True;
    }

    #! Returns the name of the child that serves a path, if any
    private:internal *string getChildName(string raw_path) {
        string path = getRelativePath(raw_path);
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
        if (child instanceof WebDavHandlerProxy && !child.handlerClassIsRestricted()) {
            rv += cast<WebDavHandlerProxy>(child).getPathHandlers(raw_path);
        }
        return rv;
    }

    #! Returns the children and, for each child that is a proxy itself, the handlers below it
    private:internal list<object> getHostedHandlers() {
        list<object> rv = ();
        foreach AbstractWebDavHandler child in (m_ifaces.iterator()) {
            rv += child;
            if (child instanceof WebDavHandlerProxy && !child.handlerClassIsRestricted()) {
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
        if (DestMethods{hdr.method}) {
            *hash<UrlInfo> dest_url = parseURL(hdr.destination);
            if (getChildName(dest_url.path ?? hdr.destination) !== name) {
                return response(502, "the destination is not in the collection %y of the source", name);
            }
        }
        # the child that authenticated the request serves it, and no other one
        auto authentication = remove cx{AuthenticationKey};
        hash<auto> values = {};
        *hash<auto> changes;
        if (authentication instanceof WebDavProxyAuthentication && authentication.isFor(child, cx.raw_path)) {
            values = authentication.getValues();
            changes = authentication.getChanges();
        } else if (needsAuthentication(child)) {
            return response(500, "the request is refused: it was not authenticated for the collection %y", name);
        }
        cx += values;
        if (filtersRequestsFor(child)) {
            # without what the options of the child withhold, then without what those of the proxy withhold; the child
            # gets what its own authenticator set for it
            hash<HttpServer::HttpFilteredRequestInfo> filtered = child.withholdCredentialsForDispatch(cx, hdr,
                changes);
            values = filtered.cx{keys values};
            filtered = withholdRequestCredentials(filtered.cx, filtered.hdr);
            cx = values + filtered.cx;
            hdr = filtered.hdr;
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
            string path = cx.raw_path;
            path =~ s/\/+$//;
            path += "/" + it.getKey();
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
