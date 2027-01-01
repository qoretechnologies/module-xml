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
#! Filesystem WebDavHandler inteface class
public class FsWebDavHandler inherits AbstractWebDavHandler {
    private {
        #! The root directory for serving files
        string basePath;

        #! The root directory with symbolic links resolved (for the containment check in getRealPath())
        string realBasePath;
        bool debug;

        #! Lock handler for DAV Class 2 locking support
        AbstractWebDavLockHandler lock_handler;

        #! Default block size for chunked sends (32KiB)
        const BlockSize = 32 * 1024;

        #! Default I/O timeout
        const IoTimeout = 30s;

        #! Default lock timeout in seconds (10 minutes)
        const DefaultLockTimeout = 600;
    }

    #! Creates the object with an empty logger and an in-memory property handler
    /** @param path the path on the local filesystem for WebDAV file handline
        @param auth the authentication object to use to authenticate connections
    */
    constructor(string path, *HttpServer::AbstractAuthenticator auth) : AbstractWebDavHandler(auth) {
        init(path);
    }

    #! Creates the object with the given argument and an in-memory property handler
    /** @param path the path on the local filesystem for WebDAV file handline
        @param auth the authentication object to use to authenticate connections
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is given as text, not percent-encoded
    */
    constructor(string path, *HttpServer::AbstractAuthenticator auth, string virtual_relative_path_base)
            : AbstractWebDavHandler(auth, virtual_relative_path_base) {
        init(path);
    }

    #! Creates the object with the given arguments
    /** @param path the path on the local filesystem for WebDAV file handline
        @param auth the authentication object to use to authenticate connections
        @param property_handler to handle properties
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is given as text, not percent-encoded
    */
    constructor(string path, *HttpServer::AbstractAuthenticator auth, AbstractWebDavPropertyHandler property_handler,
            string virtual_relative_path_base = "/")
             : AbstractWebDavHandler(auth, property_handler, virtual_relative_path_base) {
        init(path);
    }

    #! Creates the object with the given arguments
    /** @param path the path on the local filesystem for WebDAV file handline
        @param auth the authentication object to use to authenticate connections
        @param logger the logger
        @param property_handler to handle properties
        @param virtual_relative_path_base the virtual base path for WebDavHandler requests; this path will be
        stripped from requests internally when serving WebDavHandler resources; it is given as text, not percent-encoded
    */
    constructor(string path, *HttpServer::AbstractAuthenticator auth, Logger logger,
            AbstractWebDavPropertyHandler property_handler = new InMemoryWebDavPropertyHandler(),
            string virtual_relative_path_base = "/") : AbstractWebDavHandler(auth, logger, property_handler,
                virtual_relative_path_base) {
        init(path);
    }

    #! Common constructor initialization
    private init(string path) {
        # the root is the creator's: refused before it is used if the creating code is restricted from the file system
        if (SandboxManager::isCallerRestricted(DOM_FILESYSTEM)) {
            throw "PERMISSION-DENIED", sprintf("WebDAV root %y cannot be used: the calling code is restricted from the "
                "FILESYSTEM functional domain", path);
        }
        basePath = normalize_dir(path) + "/";
        if (!is_dir(basePath)) {
            throw "WEBDAV-BASE-PATH-ERROR", sprintf("path %y is not a directory", path);
        }
        # resolve symbolic links in the root once, so getRealPath() can reject any request path that resolves
        # outside the root through a symbolic link as well as through ".." components
        realBasePath = normalize_dir(realpath(basePath)) + "/";
        lock_handler = new InMemoryWebDavLockHandler();
    }

    #! Converts a request path to a normalized real path on the filesystem in the root WebDavHandler directory
    /** The request path is decoded, resolved against the root directory, and the result is required to stay within it:
        a path that leads out of the root through a symbolic link is rejected.  This is enforced for every method and
        for the \c Destination header of \c COPY and \c MOVE.

        @throw WEBDAVHANDLER-FORBIDDEN the path resolves outside the root WebDavHandler directory
        @throw WEBDAVHANDLER-PATH-ERROR the path cannot be used; see @ref decodePath()
    */
    private string getRealPath(string raw_path) {
        string path = getRelativePath(raw_path);
        path = normalize_dir(basePath + path, "/");
        if (path =~ /\/$/) {
            splice path, -1;
        }
        if (!pathWithinRoot(path)) {
            throw "WEBDAVHANDLER-FORBIDDEN", sprintf("request path %y resolves outside the WebDAV root directory",
                raw_path);
        }
        return path;
    }

    #! Returns the names of the entries of a directory that are served
    /** Left out are the entries that no request can name: see @ref isServed(), and symbolic links that lead out of the
        root directory.  Names that no response can give, as they are not valid text, are left out too: the number of
        these is logged

        @param path a normalized path of a directory in the handler's directory

        @since %WebDavHandler 1.5
    */
    private list<string> getEntries(string path) {
        list<string> rv = ();
        int unusable = 0;
        Dir d();
        d.chdir(path);
        foreach string name in (d.list()) {
            if (!FsWebDavHandler::isText(name)) {
                ++unusable;
            } else {
                string entry = path + DirSep + name;
                if (isServed(entry) && (!is_link(entry) || pathWithinRoot(entry))) {
                    push rv, name;
                }
            }
        }
        if (unusable) {
            logError("%y: %d entr%s with a name that is not valid text left out of the list", path, unusable,
                unusable == 1 ? "y" : "ies");
        }
        return rv;
    }

    #! Returns @ref True if a path can name a resource
    /** This is not the case for the files that the property handler uses for itself, and for a symbolic link that leads
        nowhere: a file made with its name would be made where the link leads to

        @param path a normalized path in the handler's directory

        @since %WebDavHandler 1.5
    */
    private bool isServed(string path) {
        return AbstractWebDavHandler::isServed(path) && (!is_link(path) || hstat(path));
    }

    #! Returns @ref True if the name can be given in an XML document
    private static bool isText(string name) {
        try {
            return exists make_xml({"name": name});
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "INVALID-ENCODING" || ex.err == "MAKE-XML-ERROR") {
                return False;
            }
            rethrow;
        }
    }

    #! Returns @ref True if the path is a symbolic link below the root directory
    private bool isLink(string path) {
        # the root directory is served as a directory, also if it is given as a link
        return path + "/" != basePath && is_link(path);
    }

    #! Returns @ref True if the source and the destination of a copy are the same or one holds the other
    /** The entries are compared, not the texts of their paths: a symbolic link in a parent directory, or another case in
        a file system that ignores it, gives the same entry another path.  A link itself is an entry of its own; as the
        destination it is replaced and what it leads to stays

        @param src the source, which exists, as returned by @ref getEntryPath()
        @param dest the destination, also as returned by @ref getEntryPath()
        @param members if the members of the source are copied: only then a destination below the source is found
    */
    private bool overlaps(string src, string dest, bool members) {
        return isWithin(src, dest)
            # what a link leads to must not be replaced with the link
            || isWithin(normalize_dir(realpath(src)), dest)
            || (members && isWithin(dest, src));
    }

    #! Returns the path of an entry with the symbolic links in its parent directories resolved
    /** This path names the entry also when one of the links that the request names is removed or replaced

        @param path the path of the entry, whose parent directory exists
    */
    private string getEntryPath(string path) {
        return path + "/" == basePath
            ? realBasePath.substr(0, -1)
            : normalize_dir(realpath(dirname(path)) + "/" + basename(path));
    }

    #! Returns @ref True if a path is the given entry or below it
    /** @param path a path without symbolic links in its parent directories; it does not have to exist
        @param entry the path of the entry, also without links in its parent directories
    */
    private bool isWithin(string path, string entry) {
        if ((path + "/").substr(0, entry.length() + 1) == entry + "/") {
            return True;
        }
        *hash<StatInfo> info = getEntryInfo(entry);
        if (!info) {
            return False;
        }
        if (!info.inode) {
            # no file numbers: the paths are compared with the names that the directories list
            *string listed_path = getListedPath(path);
            *string listed_entry = getListedPath(entry);
            # if they cannot be told apart, they must be taken as the same: the destination is removed
            return !exists listed_path || !exists listed_entry
                || (listed_path + "/").substr(0, listed_entry.length() + 1) == listed_entry + "/";
        }
        while (True) {
            *hash<StatInfo> h = getEntryInfo(path);
            if (h && h.dev == info.dev && h.inode == info.inode) {
                return True;
            }
            string parent = dirname(path);
            if (parent == path) {
                return False;
            }
            path = parent;
        }
        return False;
    }

    #! Returns information on an entry, or @ref nothing if it does not exist; a link is an entry of its own
    private *hash<StatInfo> getEntryInfo(string path) {
        return hlstat(path);
    }

    #! Returns the path of an entry with each name below the root directory as its directory lists it
    /** In a file system that ignores case, an entry can also be found with a name that its directory does not list

        @param path a path without symbolic links in its parent directories; from the first name on that does not
        exist, it is returned as it is

        @return the path, or @ref nothing if a name exists that is not listed, also not with another case
    */
    private *string getListedPath(string path) {
        if (path.substr(0, realBasePath.length()) != realBasePath) {
            return path;
        }
        string rv = realBasePath.substr(0, -1);
        list<string> names = path.substr(realBasePath.length()).split("/");
        foreach string name in (names) {
            if (!getEntryInfo(rv + "/" + name)) {
                return rv + "/" + names[$#..].join("/");
            }
            Dir d();
            d.chdir(rv);
            list<string> listed = d.list();
            if (!inlist(name, listed)) {
                *string other = (select listed, same_ignoring_case($1, name))[0];
                if (!exists other) {
                    return;
                }
                name = other;
            }
            rv += "/" + name;
        }
        return rv;
    }

    #! Returns @ref True if the property handler uses the file, or one below the directory, for itself
    private bool holdsHandlerPath(string path) {
        if (isHandlerPath(path)) {
            return True;
        }
        if (isLink(path) || !is_dir(path)) {
            return False;
        }
        Dir d();
        d.chdir(path);
        foreach string name in (d.list()) {
            if (holdsHandlerPath(path + DirSep + name)) {
                return True;
            }
        }
        return False;
    }

    #! Returns @ref True if a copy of the source would take the place of a file of the property handler
    private bool replacesHandlerPath(string src_path, string dest_path) {
        if (isHandlerPath(src_path)) {
            return False;
        }
        if (isHandlerPath(dest_path)) {
            return True;
        }
        # a link is replaced as a link: nothing in the directory that it leads to is
        if (isLink(dest_path)) {
            return False;
        }
        if (isLink(src_path) || !is_dir(src_path)) {
            return holdsHandlerPath(dest_path);
        }
        Dir d();
        d.chdir(src_path);
        foreach string name in (d.list()) {
            if (replacesHandlerPath(src_path + DirSep + name, dest_path + DirSep + name)) {
                return True;
            }
        }
        return False;
    }

    #! Removes a file, a link or a directory; files of the property handler stay, with the directories that hold them
    private removeResource(string path) {
        if (isHandlerPath(path)) {
            return;
        }
        if (isLink(path)) {
            # what it leads to stays
            FsUtil::remove_file(path);
        } else if (!holdsHandlerPath(path)) {
            FsUtil::remove_path(path);
        } else if (is_dir(path)) {
            Dir d();
            d.chdir(path);
            map removeResource(path + DirSep + $1), d.list();
        }
    }

    #! Copies a file or a directory without the files of the property handler
    /** A symbolic link is copied as a link

        @param src_path the source
        @param dest_path the destination: a directory there has files of the property handler only
    */
    private copyResource(string src_path, string dest_path) {
        if (isHandlerPath(src_path)) {
            return;
        }
        if (isLink(src_path) || !is_dir(src_path)) {
            FsUtil::copy_file(src_path, dest_path);
            return;
        }
        bool created = !is_dir(dest_path);
        if (created && mkdir(dest_path, 0700)) {
            throw "500", sprintf("cannot create collection %y: %s", dest_path, strerror());
        }
        Dir d();
        d.chdir(src_path);
        map copyResource(src_path + DirSep + $1, dest_path + DirSep + $1), d.list();
        if (created) {
            chmod(dest_path, hstat(src_path).mode);
        }
    }

    #! Returns @ref True if the normalized filesystem path is contained in the root directory
    /** The check is performed both lexically on the normalized path and, for the longest existing ancestor of the
        path, after resolving symbolic links, so that neither \c ".." components nor a symbolic link inside the
        root can escape it.

        @param path a filesystem path already normalized by @ref Util::normalize_dir() with no trailing slash

        @return @ref True if the path is the root directory itself or a descendant of it
    */
    private bool pathWithinRoot(string path) {
        # lexical containment: basePath ends in "/", so comparing "path/" against it rejects a sibling like
        # "/base2" when the root is "/base" while accepting the root itself and any descendant
        string root = basePath.substr(0, -1);
        if (path != root && (path + "/").substr(0, basePath.length()) != basePath) {
            return False;
        }
        # symbolic-link containment: resolve the longest existing ancestor (a new resource created by PUT/MKCOL/
        # COPY/MOVE does not exist yet) and require its real path to stay within the resolved root
        string existing = path;
        while (existing != root && !hstat(existing)) {
            string parent = dirname(existing);
            if (parent == existing) {
                break;
            }
            existing = parent;
        }
        string realRoot = realBasePath.substr(0, -1);
        string realExisting;
        try {
            realExisting = normalize_dir(realpath(existing));
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "REALPATH-ERROR") {
                return False;
            }
            rethrow;
        }
        return realExisting == realRoot || (realExisting + "/").substr(0, realBasePath.length()) == realBasePath;
    }

    #! Evaluates the If header and enforces write locks before a request's method is called
    /** The If header must be true for every method (RFC 4918 section 10.4), or the request fails with status 412.
        A method that changes a resource must submit the token of every lock that applies to it (section 7), or the
        request fails with status 423:
        - PUT, POST, PROPPATCH and MKCOL: the locks of the resource and, when a new resource is created, the locks
          on its parent collection, which protect the collection's membership
        - DELETE and MOVE: the locks of the source, the locks of every member below it, and the locks on its parent
        - COPY and MOVE: the locks of the destination and, if it exists, of every member below it, and the locks on
          the destination's parent
        - LOCK of an unmapped URL, which creates a resource: the locks on its parent

        @since %WebDavHandler 1.3
    */
    private *hash<HttpResponseInfo> checkPreconditions(hash<auto> cx, hash<auto> hdr) {
        string path = cx.webdav_path;
        list<string> single = ();
        list<string> trees = ();
        list<string> members = ();
        switch (hdr.method) {
            case "PUT":
            case "POST":
            case "MKCOL":
                single += path;
                if (!hstat(path)) {
                    members += dirname(path);
                }
                break;
            case "PROPPATCH":
                single += path;
                break;
            case "DELETE":
                trees += path;
                members += dirname(path);
                break;
            case "COPY":
            case "MOVE":
                if (hdr.method == "MOVE") {
                    trees += path;
                    members += dirname(path);
                }
                if (exists cx.webdav_dest_path) {
                    string dest = cx.webdav_dest_path;
                    if (hstat(dest)) {
                        trees += dest;
                    } else {
                        single += dest;
                    }
                    members += dirname(dest);
                }
                break;
            case "LOCK":
                if (!hstat(path)) {
                    members += dirname(path);
                }
                break;
        }

        lock_handler.cleanExpired();
        *WebDavIfHeader if_header;
        if (exists hdr."if") {
            try {
                if_header = new WebDavIfHeader(hdr."if");
            } catch (hash<ExceptionInfo> ex) {
                if (ex.err == "WEBDAV-IF-HEADER-ERROR") {
                    return response(400, "%s", ex.desc);
                }
                rethrow;
            }
            # every resource of the header is checked, also if an earlier list is true
            try {
                map decodePath($1.resource), if_header.lists, exists $1.resource;
            } catch (hash<ExceptionInfo> ex) {
                if (ex.err == "WEBDAVHANDLER-PATH-ERROR") {
                    return response(400, "%s", ex.desc);
                }
                rethrow;
            }
            if (!evaluateIf(cx, if_header)) {
                return response(412, "the If header precondition is false");
            }
        }

        # the locks whose tokens must be submitted
        hash<string, hash<WebDavLockInfo>> required;
        foreach string p in (single) {
            map required{$1.token} = $1, getApplicableLocks(p);
        }
        foreach string p in (trees) {
            map required{$1.token} = $1, getApplicableLocks(p) + lock_handler.getLocksInTree(p);
        }
        foreach string p in (members) {
            if (p.length() >= basePath.length() - 1) {
                map required{$1.token} = $1, lock_handler.getLocks(p);
            }
        }
        if (!required) {
            return;
        }
        hash<string, bool> submitted = map {$1: True}, (if_header ? if_header.getStateTokens() : ());
        foreach hash<WebDavLockInfo> lock_info in (required.iterator()) {
            if (!submitted{lock_info.token} || !ownsLock(cx, lock_info)) {
                return lockedResponse(lock_info);
            }
        }
    }

    #! Returns True if the request's user may use the lock: locks created by an authenticated user belong to them
    private bool ownsLock(hash<auto> cx, hash<WebDavLockInfo> lock_info) {
        return !exists lock_info.user || lock_info.user == cx.user;
    }

    #! Returns True if the request's user may remove (\c UNLOCK) or refresh the lock
    /** By default only the user that created the lock may (see ownsLock()), as for the use of the lock by a write
        request; a subclass can override this method to allow more, for example an administrator to remove another
        user's lock

        @param cx the call context of the request; \c user is the authenticated user, if any
        @param lock_info the lock

        @since %WebDavHandler 1.3
    */
    private bool mayManageLock(hash<auto> cx, hash<WebDavLockInfo> lock_info) {
        return ownsLock(cx, lock_info);
    }

    #! Returns the locks that apply to a resource: its own, and those of its ancestors with depth infinity
    /** @param path a normalized resource path in the handler's directory

        @since %WebDavHandler 1.3
    */
    private list<hash<WebDavLockInfo>> getApplicableLocks(string path) {
        list<hash<WebDavLockInfo>> rv = lock_handler.getLocks(path);
        string root = basePath.substr(0, -1);
        string current = path;
        while (current.length() > root.length()) {
            string parent = dirname(current);
            if (parent == current) {
                break;
            }
            current = parent;
            rv += (map $1, lock_handler.getLocks(current), $1.depth == "infinity");
        }
        return rv;
    }

    #! Returns True if the If header is true: one of its lists is true (RFC 4918 section 10.4.2)
    private bool evaluateIf(hash<auto> cx, WebDavIfHeader if_header) {
        foreach hash<WebDavIfList> l in (if_header.lists) {
            *string path = exists l.resource ? getIfResourcePath(l.resource) : cx.webdav_path;
            if (evaluateIfList(path, l)) {
                return True;
            }
        }
        return False;
    }

    #! Returns True if all conditions of an If header list are true for the resource
    /** Without a path, the resource is not in this handler: it has no locks and no ETag, as one that does not exist
    */
    private bool evaluateIfList(*string path, hash<WebDavIfList> l) {
        *list<string> tokens;
        foreach hash<WebDavIfCondition> c in (l.conditions) {
            bool result;
            if (exists c.token) {
                if (!exists tokens) {
                    tokens = exists path ? (map $1.token, getApplicableLocks(path)) : ();
                }
                result = inlist(c.token, tokens);
            } else {
                result = exists path && hstat(path) && WebDavIfHeader::etagMatches(c.etag, getETag(path));
            }
            if (c.negated) {
                result = !result;
            }
            if (!result) {
                return False;
            }
        }
        return True;
    }

    #! Returns the path of a resource tagged in an If header, or @ref nothing if it is not in this handler
    private *string getIfResourcePath(string resource) {
        try {
            string path = getRealPath(resource);
            return isServed(path) ? path : NOTHING;
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "WEBDAVHANDLER-FORBIDDEN") {
                return;
            }
            rethrow;
        }
    }

    #! Returns a 423 response naming the lock whose token was not submitted (RFC 4918 section 16)
    private hash<HttpResponseInfo> lockedResponse(hash<WebDavLockInfo> lock_info) {
        return <HttpResponseInfo>{
            "code": 423,
            "hdr": {"Content-Type": MimeTypeXml + "; charset=UTF-8"},
            "body": make_xml({
                "DAV:error": {
                    "^attributes^": {"xmlns:DAV": DavNs},
                    "DAV:lock-token-submitted": {"DAV:href": lock_info.href ?? lock_info.resource},
                },
            }),
        };
    }

    #! Returns the content type for the file based on its extension
    private *string getContentType(string filePath) {
        return get_mime_type_from_ext(filePath, MimeTypeOctetStream);
    }

    #! Returns resources for use in a PROPFIND request based on a StatInfo hash
    private hash<auto> hstat2Resource(string path, string displayname, hash<StatInfo> h) {
        # NOTE: the "{} +" prefix is required to keep the value type of the hash as "auto"; a hash
        # literal takes its value type from the values actually present, which would otherwise narrow
        # this hash to "hash<string, *string>" for non-directories and make the
        # "DAV:getcontentlength" assignment below fail with a RUNTIME-TYPE-ERROR
        hash<auto> rv = {} + {
            "DAV:displayname": displayname,
            # creationdate uses ISO-8601 format
            "DAV:creationdate": h.ctime.format("YYYY-MM-DDTHH:mm:SSZ"),
            # getlastmodified is an HTTP date (RFC 4918 section 15.7)
            "DAV:getlastmodified": httpDate(h.mtime),
            "DAV:getetag": getETag(path),
            "DAV:resourcetype": h.type == "DIRECTORY" ? {"DAV:collection": NOTHING} : "",
            "DAV:getcontenttype": h.type == "DIRECTORY" ? MimeTypeText : getContentType(path),
            "DAV:supportedlock": NOTHING,
            "DAV:lockdiscovery": NOTHING,
        };
        if (h.type != "DIRECTORY") {
            rv."DAV:getcontentlength" = h.size;
        };
        return rv;
    }

    #! Returns responses for each relevant resource
    private:internal list<hash<auto>> preparePropFindResponse(hash<auto> cx, string depth = "infinity",
            hash<StatInfo> h, bool all_props, *hash<string, hash<string, bool>> additional_props) {
        string local_path = cx.webdav_path;
        # the entries of a collection have an encoded path already
        string href = cx.webdav_href ?? getHref(cx);
        string display_name = cx.webdav_name ?? basename(regex_subst(decodePath(cx.raw_path), "/+$", ""));
        bool is_dir = (h.type == "DIRECTORY");

        list<hash<auto>> res = ();
        res += preparePropFindXmlResponse(local_path, href, is_dir, hstat2Resource(local_path,
            display_name, h), all_props, additional_props);

        if (is_dir && depth != "0") {
            string parent = href;
            parent =~ s/\/$//;
            # the directories from the one of the request to this one: a link can lead back to them
            list<string> dirs = (cx.webdav_dirs ?? ()) + getFileId(local_path, h);
            foreach string name in (getEntries(local_path)) {
                string local_name = local_path + DirSep + name;
                *hash<StatInfo> info = hstat(local_name);
                if (!info) {
                    continue;
                }
                string child = parent + "/" + encodePath(name);
                if (depth == "infinity" && info.type == "DIRECTORY"
                    && !(is_link(local_name) && inlist(getFileId(local_name, info), dirs))) {
                    # Create updated context for subdirectory recursion
                    hash<auto> child_cx = cx + {
                        "webdav_path": local_name,
                        "webdav_href": child,
                        "webdav_name": name,
                        "webdav_dirs": dirs,
                    };
                    res += preparePropFindResponse(child_cx, depth, info, all_props, additional_props);
                } else {
                    res += preparePropFindXmlResponse(local_name, child, info.type == "DIRECTORY",
                        hstat2Resource(local_name, name, info), all_props, additional_props);
                }
            }
        }

        return res;
    }

    #! Returns a text that is the same only for the same file or directory
    /** @param path the path of the file or directory
        @param h the information on it
    */
    private string getFileId(string path, hash<StatInfo> h) {
        # no file numbers: the path without links is used
        return h.inode ? sprintf("%d-%d", h.dev, h.inode) : realpath(path);
    }

    private:internal string getETag(string path) {
        hash<StatInfo> h = hstat(path);
        # an entity-tag is a quoted string (RFC 9110 section 8.8.3)
        return sprintf("\"%d-%d-%s\"", h.inode, h.size, format_date("YYYYMMDDTHHmmSS", h.mtime));
    }

    private:internal hash<HttpResponseInfo> internalGet(hash<auto> cx, hash<auto> hdr, *data body,
            bool get = True) {
        # load file
        string path = cx.webdav_path;
        *hash<StatInfo> h = hstat(path);
        if (!h) {
            return response(404, "%s: %s", path, strerror());
        }

        string ct;
        bool dir;

        switch (h.type) {
            case "DIRECTORY": {
                ct = MimeTypeText;
                dir = True;
                break;
            }

            case "REGULAR":
            case "SYMBOLIC-LINK": {
                ct = getContentType(path);
                break;
            }

            default:
                return response(404, "%s: not a regular file (%s)", path, h.type);
        }

        hash<HttpResponseInfo> rv = <HttpResponseInfo>{
            "code": 200,
            "hdr": {
                "Content-Type": ct,
                "ETag": getETag(path),
                # WebDAV properties such as DAV:getcontentlength are given by PROPFIND, never as header fields: a
                # field name is an HTTP token, which has no ":"
                "Last-Modified": httpDate(h.mtime),
            },
        };
        if (dir) {
            # the list of the directory's entries, which is empty for an empty directory; a directory is never
            # opened as a file
            if (get) {
                rv.body = getDirectoryList(path).toBinary();
            }
        } else if (get) {
            # Stream the file as a chunked response. HttpResponseInfo.chunked_body lets the
            # async framework drive the chunked send via the underlying socket; the handler
            # never has to touch the socket directly.
            rv.chunked_body = new FileInputStream(path, IoTimeout);
        }
        return rv;
    }

    #! returns a date as an HTTP date: UTC in the IMF-fixdate form (RFC 9110 section 5.6.7)
    private:internal static string httpDate(date d) {
        return gmtime(d).format("Dy, DD Mon YYYY HH:mm:SS") + " GMT";
    }

    private:internal *string getDirectoryList(string path) {
        return (foldl $1 + "\n" + $2, getEntries(path)) ?? "";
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
    private hash<HttpResponseInfo> handleGetImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        # True = GET, False = HEAD
        return internalGet(cx, hdr, body, True);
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
        - \c peer-info: a hash of socket information for the remote socket (as returned by
          @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys
        will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private hash<HttpResponseInfo> handleHeadImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        # True = GET, False = HEAD
        return internalGet(cx, hdr, body, False);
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
        - \c peer-info: a hash of socket information for the remote socket (as returned by
          @ref Qore::Socket::getPeerInfo())
        - \c url: a hash of broken-down URL information (as returned from @ref Qore::parse_url())
        - \c id: the unique HTTP connection ID
        - \c ssl: @ref True "True" if the request was encrypted with HTTPS, @ref False "False" if not
        - \c listener-id: the HTTP server listener ID (see HttpServer::getListenerInfo())
        - \c user: the current RBAC username (if any)
        - \c root_path: the root URL path matched if the request was matched by a URL prefix
        @param hdr incoming header hash; all keys will be converted to lower-case, additionally the following keys
        will be present:
        - \c method: the HTTP method received (ie \c "GET", \c "POST", etc)
        - \c path: the HTTP path given in the request, after processing by @ref Qore::decode_uri_request()
        - \c http_version: the HTTP version number in the request (ex: \c "1.0", \c "1.1", or \c "2.0")
        @param body message body, if any

        @return the response to the HTTP request
    */
    private hash<HttpResponseInfo> handlePostImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        string path = cx.webdav_path;
        if (path =~ /\/$/) {
            return response(400, "root directory already exists");
            # handle dir creation
            # or error
        }

        *hash<StatInfo> h = hstat(path);

        string dirPath = dirname(path);
        Dir d();
        d.chdir(dirPath);
        if (!d.exists()) {
            return response(409, "Parent collection does not exist");
        }

        # Save data. Branch on whether the framework buffered the body or chose to stream
        # it (controlled by AbstractWebDavHandler::wantsBodyStreaming): when `body` is
        # populated we got a buffered payload; when it's NOTHING the framework is delivering
        # the body incrementally and we drain it via streamBodyToOutputStream(). The
        # streaming branch writes to a temp path first and renames into place atomically so
        # a mid-upload failure doesn't leave a partial file at the target.
        try {
            if (exists body) {
                File f();
                if (f.open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644, "UTF-8")) {
                    return response(500, "Could not create new file: %s", strerror());
                }
                # Store representation bytes without transcoding text to the file encoding.
                f.write(body instanceof string ? body.toBinary() : body);
            } else {
                string tmp_path = path + ".webdav-upload";
                on_error if (is_file(tmp_path)) unlink(tmp_path);
                FileOutputStream fos(tmp_path);
                AbstractWebDavHandler::streamBodyToOutputStream(cx, hdr, fos, IoTimeout);
                fos.close();
                rename(tmp_path, path);
            }
        } catch (hash<ExceptionInfo> ex) {
            # a streamed body that is too large or stopped arriving
            *hash<HttpResponseInfo> body_error = AbstractWebDavHandler::getBodyReadErrorResponse(ex);
            if (body_error) {
                return body_error;
            }
            return response(400, "Destination path is not a regular file");
        }

        hash<auto> hdr_resp = {
            "ETag": getETag(path),
        };
        # PUT of new resource gave should be 201 or 204, update is 200
        return response(201, hdr_resp);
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
    */
    private hash<HttpResponseInfo> handlePutImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        string path = cx.webdav_path;

        # PUT cannot target a collection (path ending with /)
        if (path =~ /\/$/) {
            return response(405, "Cannot PUT to a collection");
        }

        # Check if parent directory exists
        string dirPath = dirname(path);
        if (!is_dir(dirPath)) {
            return response(409, "Parent collection does not exist");
        }

        *hash<StatInfo> h = hstat(path);
        bool is_new = !h;

        # Cannot PUT over a directory
        if (h && h.type == "DIRECTORY") {
            return response(405, "Cannot PUT over a collection");
        }

        # Save data. Branch on whether the framework buffered the body or chose to stream
        # it (controlled by AbstractWebDavHandler::wantsBodyStreaming): when `body` is
        # populated we got a buffered payload; when it's NOTHING the framework is delivering
        # the body incrementally and we drain it via streamBodyToOutputStream(). The
        # streaming branch writes to a temp path first and renames into place atomically so
        # a mid-upload failure doesn't leave a partial file at the target.
        try {
            if (exists body) {
                File f();
                if (f.open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644)) {
                    return response(500, "Could not create/update file: %s", strerror());
                }
                # Store representation bytes without transcoding text to the file encoding.
                f.write(body instanceof string ? body.toBinary() : body);
            } else {
                string tmp_path = path + ".webdav-upload";
                on_error if (is_file(tmp_path)) unlink(tmp_path);
                FileOutputStream fos(tmp_path);
                AbstractWebDavHandler::streamBodyToOutputStream(cx, hdr, fos, IoTimeout);
                fos.close();
                rename(tmp_path, path);
            }
        } catch (hash<ExceptionInfo> ex) {
            # a streamed body that is too large or stopped arriving
            *hash<HttpResponseInfo> body_error = AbstractWebDavHandler::getBodyReadErrorResponse(ex);
            if (body_error) {
                return body_error;
            }
            return response(500, "Error writing file: %s", ex.desc);
        }

        hash<auto> hdr_resp = {
            "ETag": getETag(path),
        };

        # RFC 4918: 201 Created for new resources, 204 No Content for updates
        return response(is_new ? 201 : 204, hdr_resp);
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
    */
    private hash<HttpResponseInfo> handleDeleteImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        string path = cx.webdav_path;

        *hash<StatInfo> h = hstat(path);
        if (!h) {
            return response(404, "%s: %s", path, strerror());
        }

        # a link in the path of the request can be in the directory that is removed
        removeResource(getEntryPath(path));
        deleteProperties(path);
        return response(204);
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
    */
    private hash<HttpResponseInfo> handleCopyImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        return doCopyMoveIntern(cx, hdr, body, True);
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
    */
    private hash<HttpResponseInfo> handleMoveImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        return doCopyMoveIntern(cx, hdr, body, False);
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
    */
    private hash<HttpResponseInfo> handleLockImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        string path = cx.webdav_path;

        if (!body) {
            # body is already buffered by the async HttpServer framework; no need to fetch
        }

        # Check for lock refresh (If header with lock token, no body)
        if (!body && hdr."if") {
            return handleLockRefresh(cx, path, hdr);
        }

        if (!body) {
            return response(400, "missing message body in LOCK request");
        }

        # Parse the mandatory XML body
        hash<auto> request_xml;
        try {
            request_xml = getXml(body);
        } catch (hash<ExceptionInfo> ex) {
            return response(400, "%s: %s", ex.err, ex.desc);
        }

        # Validate Depth header
        string depth = hdr.depth ?? "infinity";
        if (depth != "0" && depth != "infinity") {
            return response(400, "invalid Depth header value: %y for LOCK request; "
                "only Depth: \"0\" or \"infinity\" accepted", hdr.depth);
        }

        # Parse lockinfo from XML
        if (!request_xml."DAV:lockinfo") {
            return response(400, "XML body does not contain 'lockinfo' root tag");
        }

        hash<auto> lockinfo = request_xml."DAV:lockinfo";

        # Extract lock scope (exclusive or shared)
        string scope;
        if (FsWebDavHandler::hasElement(lockinfo."DAV:lockscope", "DAV:exclusive")) {
            scope = "exclusive";
        } else if (FsWebDavHandler::hasElement(lockinfo."DAV:lockscope", "DAV:shared")) {
            scope = "shared";
        } else {
            return response(400, "lockscope must be 'exclusive' or 'shared'");
        }

        # Extract lock type (must be "write" per RFC 4918)
        if (!FsWebDavHandler::hasElement(lockinfo."DAV:locktype", "DAV:write")) {
            return response(400, "locktype must be 'write'");
        }

        # Extract owner info (optional)
        auto owner = lockinfo."DAV:owner";

        # Parse timeout header
        int timeout = parseTimeout(hdr.timeout);

        # Check if the resource exists (can lock non-existent resources in some cases)
        *hash<StatInfo> h = hstat(path);

        # Generate lock token
        string token = lock_handler.generateLockToken();

        # Create lock info
        hash<WebDavLockInfo> lock_info = <WebDavLockInfo>{
            "token": token,
            "resource": path,
            "scope": scope,
            "type": "write",
            "depth": depth,
            "owner": owner,
            "timeout": timeout,
            "expires": timeout == 0 ? 9999-12-31 : now() + seconds(timeout),
            "user": cx.user,
            "href": getHref(cx),
        };

        # Try to acquire the lock
        try {
            lock_handler.lock(path, lock_info);
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "LOCK-CONFLICT") {
                return response(423, "%s", ex.desc);
            }
            if (ex.err == "WEBDAVHANDLER-ERROR") {
                return response(ex.arg ?? 500, "%s", ex.desc);
            }
            rethrow;
        }

        # Build lock discovery response
        hash<auto> resp = buildLockDiscoveryResponse(lock_info);

        return <HttpResponseInfo>{
            "code": h ? 200 : 201,
            "hdr": {
                "Lock-Token": sprintf("<%s>", token),
                "Content-Type": MimeTypeXml + "; charset=UTF-8",
            },
            "body": make_xml(resp),
        };
    }

    #! Handles lock refresh requests
    /** only the user that may manage the lock can refresh it (see mayManageLock()); the request of another user is
        refused with \c 423 Locked, as a write request with the lock token of another user's lock is
    */
    private hash<HttpResponseInfo> handleLockRefresh(hash<auto> cx, string path, hash<auto> hdr) {
        # Extract lock token from If header
        # Format: (<urn:uuid:...>) or (Not <urn:uuid:...>)
        *string if_header = hdr."if";
        if (!if_header) {
            return response(400, "Lock refresh requires If header with lock token");
        }

        # the If header names the lock to refresh; it may be the lock of a collection that contains the resource
        # with depth infinity (RFC 4918 section 9.10.2)
        hash<string, hash<WebDavLockInfo>> applicable = map {$1.token: $1}, getApplicableLocks(path);
        *hash<WebDavLockInfo> lock_info;
        foreach string tok in (new WebDavIfHeader(if_header).getStateTokens()) {
            if (applicable{tok}) {
                lock_info = applicable{tok};
                break;
            }
        }
        if (!lock_info) {
            return response(412, "the If header names no lock of this resource");
        }
        # the lock token is not a capability: the lock of another user cannot be refreshed with it (issue #6797)
        if (!mayManageLock(cx, lock_info)) {
            return lockedResponse(lock_info);
        }
        string token = lock_info.token;

        # Parse new timeout
        int timeout = parseTimeout(hdr.timeout);

        # Refresh the lock
        if (!lock_handler.refresh(token, timeout)) {
            return response(412, "Failed to refresh lock");
        }

        # Update lock_info with new timeout for response
        lock_info.timeout = timeout;
        lock_info.expires = timeout == 0 ? 9999-12-31 : now() + seconds(timeout);

        # Build response
        hash<auto> resp = buildLockDiscoveryResponse(lock_info);

        return <HttpResponseInfo>{
            "code": 200,
            "hdr": {
                "Lock-Token": sprintf("<%s>", token),
                "Content-Type": MimeTypeXml + "; charset=UTF-8",
            },
            "body": make_xml(resp),
        };
    }

    #! Parses the Timeout header value
    /** @param timeout_header the Timeout header value (e.g., "Second-3600", "Infinite")
        @return timeout in seconds, or 0 for infinite
    */
    private int parseTimeout(*string timeout_header) {
        if (!timeout_header) {
            return DefaultLockTimeout;
        }

        # Handle multiple timeout values (comma-separated), use first valid one
        list<string> timeouts = timeout_header.split(",");
        foreach string t in (timeouts) {
            t = trim(t);
            if (t == "Infinite") {
                return 0;
            }
            if (t =~ /^Second-([0-9]+)$/) {
                *list<*string> m = (t =~ x/^Second-([0-9]+)$/);
                if (m && m[0]) {
                    return m[0].toInt();
                }
            }
        }

        return DefaultLockTimeout;
    }

    #! Builds the lock discovery XML response
    private hash<auto> buildLockDiscoveryResponse(hash<WebDavLockInfo> lock_info) {
        string timeout_str = lock_info.timeout == 0 ? "Infinite" : sprintf("Second-%d", lock_info.timeout);

        hash<auto> activelock = {
            "DAV:locktype": {"DAV:write": NOTHING},
            "DAV:lockscope": lock_info.scope == "exclusive"
                ? {"DAV:exclusive": NOTHING}
                : {"DAV:shared": NOTHING},
            "DAV:depth": lock_info.depth,
            "DAV:timeout": timeout_str,
            "DAV:locktoken": {"DAV:href": lock_info.token},
            "DAV:lockroot": {"DAV:href": lock_info.href ?? lock_info.resource},
        };

        if (lock_info.owner) {
            activelock."DAV:owner" = lock_info.owner;
        }

        return {
            "DAV:prop": {
                "^attributes^": {"xmlns:DAV": DavNs},
                "DAV:lockdiscovery": {
                    "DAV:activelock": activelock,
                },
            },
        };
    }

    private string getLockToken() {
%ifndef NO_UUID
        return sprintf("urn:uuid:%s", UUID::get());
%else
        return sprintf("qoreopaquelocktoken:%s", get_random_string(64));
%endif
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
    */
    private hash<HttpResponseInfo> handleUnlockImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        string path = cx.webdav_path;

        # Lock-Token header is required for UNLOCK
        *string lock_token_header = hdr."lock-token";
        if (!lock_token_header) {
            return response(400, "UNLOCK requires Lock-Token header");
        }

        # Parse the token from the header - format: <token>
        *list<*string> matches = (lock_token_header =~ x/<([^>]+)>/);
        if (!matches || !matches[0]) {
            return response(400, "Invalid Lock-Token header format");
        }
        string token = matches[0];

        # Verify the lock exists
        *hash<WebDavLockInfo> lock_info = lock_handler.getLock(token);
        if (!lock_info) {
            return response(409, "Lock token not found");
        }

        # the resource must be in the scope of the lock (RFC 4918 section 9.11)
        if (!inlist(token, map $1.token, getApplicableLocks(path))) {
            return response(409, "Lock token does not match resource");
        }

        # only the lock's owner may remove it: the lock token is not a capability (RFC 4918 section 9.11.1: 403
        # Forbidden when the current principal does not have permission to remove the lock; issue #6797)
        if (!mayManageLock(cx, lock_info)) {
            return response(403, "the lock belongs to another user");
        }

        # Release the lock at its root
        if (!lock_handler.unlock(lock_info.resource, token)) {
            return response(409, "Failed to release lock");
        }

        # RFC 4918: UNLOCK returns 204 No Content on success
        return response(204);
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
    */
    private hash<HttpResponseInfo> handleMkcolImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        if (!body) {
            # body is already buffered by the async HttpServer framework; no need to fetch
        }

        # litmus: MKCOL with weird body must fail (RFC2518:8.3.1)
        if (exists body) {
            return response(415, "Unsupported Media Type");
        }

        # don't allow dirs creation out of given prefix
        string dir_path;
        try {
            dir_path = cx.webdav_path;
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "WEBDAVHANDLER-FORBIDDEN") {
                return response(403, "Forbidden");
            };
            rethrow;
        }

        if (dir_path =~ /\/$/) {
            dir_path = dir_path.substr(0, dir_path.size()-1);
        }

        # litmus: MKCOL on existing collection should return 405
        if (is_dir(dir_path)) {
            return response(405, "Collection Already Exists");
        } else if (!is_dir(normalize_dir(dir_path + "/.."))) {
            return response(409, "Previous directories in the path do not exist");
        }

        Dir d();
        d.chdir(dir_path);
        try {
            d.create(0755);
        } catch (hash<ExceptionInfo> ex) {
            return resp500("Could not create directory structure");
        }

        return response(201);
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
    */
    private hash<HttpResponseInfo> handlePropfindImpl(hash<auto> cx, hash<auto> hdr, *data body) {
        #if (debug) {
            #printf("FsWebDavHandler::handlePropfindImpl() PPP: \n%N\n%N\n%N\n", cx, hdr, body);
        #}
        string path = cx.webdav_path;
        *hash<StatInfo> h = hstat(path);
        if (!h) {
            return response(404, "%s: %s", path, strerror());
        }

        # property map: ns -> property -> True
        hash<string, hash<string, bool>> additional_props;
        bool all_props = False;
        if (!body) {
            # body is already buffered by the async HttpServer framework; no need to fetch
        }
        if (body) {
            # parse the mandatory XML body
            hash<auto> request_xml;
            try {
                request_xml = getXml(body);
            } catch (hash<ExceptionInfo> ex) {
                return response(400, "%s: %s", ex.err, ex.desc);
            }

            #printf("propfind: %N\n", request_xml);

            if (!request_xml.hasKey("DAV:propfind")) {
                return response(400, "XML body does not contain 'propfind' root tag");
            }

            if (request_xml."DAV:propfind"."DAV:prop") {
                foreach hash<auto> i in (request_xml."DAV:propfind"."DAV:prop".pairIterator()) {
                    string key = i.key;
                    key =~ s/[^:]+://g;
                    string ns = (i.key =~ x/^([a-z0-9_]+:)/i)[0] ?? DavNs;

                    *string full_ns = nsinfo.nsmap{ns};
                    if (!exists full_ns) {
                        return response(400, "unknown namespace prefix %y", ns);
                    }

                    map additional_props{full_ns}{key} = True, (i.value ?? True);
                }
            } else if (request_xml."DAV:propfind".hasKey("DAV:allprop")) {
                all_props = True;
            }
            if (debug) {
                printf("FsWebDavHandler::handlePropfindImpl() additional_props: %N\n", additional_props);
            }
        } else {
            all_props = True;
        }

        # prepare response
        hash<auto> resp;
        resp."DAV:multistatus"."DAV:response" = preparePropFindResponse(cx, hdr.depth, h, all_props, additional_props);
        resp."DAV:multistatus"."^attributes^" = {"xmlns:DAV": "DAV:"};
        if (debug) {
            printf("FsWebDavHandler::handlePropfindImpl() PPP: \n%N\n%N\n%N\n", cx, hdr, resp);
            printf("PROPFIND RV: %y\nxml: %s\n", resp, make_xml(resp, XGF_ADD_FORMATTING));
        }
        return <HttpResponseInfo>{
            "code": 207,
            "hdr": {"Content-Type": MimeTypeXml + "; charset=UTF-8"},
            "body": make_xml(resp),
        };
    }

    #! Internal method for handling PROPPATCH requests
    /** Create, change and delete one or more properties on a resource in a single atomic action

        @param href the resource URL, updated when path normalization is required
        @param cx the HTTP call context
        @param hdr as hash HTTP headers
        @param request_xml the parsed XML in the request
        @param actions a list of set and remove actions to execute on the given properties

        @return a status map of HTTP code -> namespace -> property -> True

        @throw WEBDAVHANDLER-ERROR an error occured
    */
    private *hash<string, hash<string, hash<string, bool>>> handleProppatchImpl(reference<string> href, hash<auto> cx,
            hash<auto> hdr, *hash<auto> request_xml, *list<hash<PropPatchActionInfo>> actions) {
        string path = cx.webdav_path;
        href = getHref(cx);

        *hash<StatInfo> h = hstat(path);
        if (!h) {
            throw "WEBDAVHANDLER-ERROR", sprintf("%s: %s", path, strerror()), 404;
        }

        # property status map: code -> ns -> property -> True
        hash<string, hash<string, hash<string, bool>>> status_map;

        # verify and then execute property updates
        if (request_xml) {
            *hash<string, hash<string, hash<string, bool>>> verify_status_map = verifyPropertyUpdates(path, actions);
            if (verify_status_map) {
                status_map = verify_status_map;
            } else {
                foreach hash<PropPatchActionInfo> action in (actions) {
                    #printf("action: %y\n", action);
                    if (action.action == PPA_Set) {
                        property_handler.set(path, action.ns, action.prop, action.val);
                        status_map{200}{action.ns}{action.prop} = True;
                    } else {
                        property_handler.del(path, action.ns, action.prop);
                        status_map{200}{action.ns}{action.prop} = True;
                    }
                }
            }
        }
        return status_map;
    }

    #! Verifies that all property updates can be performed before executing them
    private *hash<string, hash<string, hash<string, bool>>> verifyPropertyUpdates(string path, *list<hash<PropPatchActionInfo>> actions) {
        hash<string, hash<string, hash<string, bool>>> status_map;

        # verify that all operations can succeed
        map status_map{409}{DavNs}{$1.prop} = True, actions, $1.ns == DavNs;

        # all updates fail if one fails
        if (!status_map) {
            return;
        }

        # set a 424 status for all other updates
        map status_map{424}{$1.ns}{$1.prop} = True, actions, !status_map{409}{$1.ns}{$1.prop};

        return status_map;
    }

    #! Processes copies and moves including properties
    private:internal hash<HttpResponseInfo> doCopyMoveIntern(hash<auto> cx, hash<auto> hdr, *data body, bool copy_props) {
        bool created;
        try {
            created = internalCopyMove(cx, hdr, body, copy_props);
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err =~ /^[0-9]{3}$/) {
                return response(ex.err.toInt(), "%s", ex.desc);
            } else if (ex.err == "WEBDAVHANDLER-FORBIDDEN") {
                return response(403, "Cannot copy out of current jail");
            }
            rethrow;
        }

        # 201 for a new destination resource, 204 for an existing one that was replaced (RFC 4918 section 9.8.5)
        return response(created ? 201 : 204);
    }

    #! Returns True if the parsed element has the given child element; an empty child element has no value
    private static bool hasElement(auto element, string name) {
        return element.typeCode() == NT_HASH && element.hasKey(name);
    }

    #! Copies or moves the file and any properties; returns True if the destination did not exist before
    private:internal bool internalCopyMove(hash<auto> cx, hash<auto> hdr, *data body, bool copy_props) {
        if (!body) {
            # body is already buffered by the async HttpServer framework; no need to fetch
        }

        string dest_path = cx.webdav_dest_path;
        string src_path = cx.webdav_path;
        # TODO/FIXME: it's same code as in MKCOL -> new method?
        if (dest_path =~ /\/$/) {
            dest_path = dest_path.substr(0, dest_path.size()-1);
        }

        # COPY accepts Depth "0" or "infinity", the default (RFC 4918 section 9.8.3); MOVE acts on a collection as
        # with "infinity", which is the only value a client may send (section 9.9.2)
        # the string "0" is a valid value but false in a boolean context
        *string depth = exists hdr.depth ? hdr.depth.lwr() : NOTHING;
        if (exists depth && depth != "0" && depth != "infinity") {
            throw "400", sprintf("invalid Depth header value %y; only \"0\" or \"infinity\" are accepted", hdr.depth);
        }
        if (hdr.method == "MOVE" && exists depth && depth != "infinity") {
            throw "403", "Cannot MOVE with specified depth";
        }

        # refused before anything is changed
        if (!hstat(src_path)) {
            throw "404", sprintf("%s: %s", src_path, strerror());
        }

        # copy to self -> 403
        if (src_path == dest_path) {
            throw "403", "Cannot copy to self";
        }

        # copy to root -> 403
        if (dest_path + "/" == basePath) {
            throw "403", "Cannot copy to root";
        }

        # check that destination directory exists. It should not be created
        string dest_dir = dirname(dest_path);
        if (!is_dir(dest_dir)) {
            throw "409", "Target collection does not exist";
        }

        # the entries are used for everything that reads or changes the file system: a link in a path of the request can
        # be in the directory that is replaced or removed.  The property handler knows the paths of the request
        string src = getEntryPath(src_path);
        string dest = getEntryPath(dest_path);

        # a link has no members: it is copied as a link with each depth
        bool shallow = depth == "0" && !isLink(src) && is_dir(src);
        # a copy without the members of the source can go below the source
        if (overlaps(src, dest, !shallow && !isLink(src))) {
            throw "403", "The source and the destination must not be the same or contain each other";
        }

        # check Overwrite header
        bool created = !hlstat(dest);
        if (!created && hdr.overwrite == "F") {
            throw "412", "Target does exist and it cannot be overwriten";
        }
        if (!shallow && replacesHandlerPath(src, dest)) {
            throw "403", "Cannot replace a file of the property handler";
        }
        if (!created) {
            removeResource(dest);
        }
        if (shallow) {
            # a shallow copy creates the collection and its properties, but not its members
            if (!is_dir(dest) && mkdir(dest)) {
                throw "500", sprintf("cannot create collection %y: %s", dest_path, strerror());
            }
        } else {
            copyResource(src, dest);
        }

        if (copy_props) {
            copyProperties(src_path, dest_path);
        } else {
            moveProperties(src_path, dest_path);
            removeResource(src);
        }
        return created;
    }
} # class FsWebDavHandler
} # namespace WebDavHandler
