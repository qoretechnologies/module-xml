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

#! A file-based property handler that persists properties to a JSON file
/** This handler stores WebDAV properties in a JSON file, allowing properties to persist
    across server restarts. The file is stored in the WebDAV base directory, but it is no entry of the directory that
    is served; see @ref isOwnPath().
*/
public class FileWebDavPropertyHandler inherits AbstractWebDavPropertyHandler {
    private {
        #! Read-write lock for atomicity
        RWLock m_lock();

        #! Path to the properties file
        string props_file;

        #! Property cache; URL -> namespace -> property -> value
        hash<string, hash<string, hash<auto>>> m_cache = {};

        #! Debug flag
        bool debug;

        #! Dirty flag to track if cache needs to be saved
        bool dirty = False;

        #! @ref True if the directory of the properties file takes names that differ only in case as the same name
        *bool ignores_case;
    }

    #! Creates the handler with the given properties file path
    /** @param base_path the base directory for WebDAV files
        @param filename the name of the properties file (default: .webdav-props.json)
    */
    constructor(string base_path, string filename = ".webdav-props.json") {
        # the path is the creator's: refused before it is used if the creating code is restricted from the file system
        if (SandboxManager::isCallerRestricted(DOM_FILESYSTEM)) {
            throw "PERMISSION-DENIED", sprintf("property directory %y cannot be used: the calling code is restricted "
                "from the FILESYSTEM functional domain", base_path);
        }
        props_file = normalize_dir(base_path) + "/" + filename;
        load();
    }

    #! Destructor - ensures properties are saved
    destructor() {
        if (dirty) {
            save();
        }
    }

    #! Retrieves the value(s) of the given properties in the given namespace
    *hash<auto> get(string resource, string ns = DavNs, list<string> prop_names) {
        AutoReadLock al(m_lock);
        if (debug) {
            printf("FileWebDavPropertyHandler::get(%y, %y) %s: %y\n", prop_names, ns, resource,
                m_cache{resource}{ns}{prop_names});
        }
        return m_cache{resource}{ns}{prop_names};
    }

    #! Retrieves the value(s) of the given properties in the given namespace
    auto get(string resource, string ns = DavNs, string prop_name) {
        AutoReadLock al(m_lock);
        if (debug) {
            printf("FileWebDavPropertyHandler::get(%y, %y) %s: %y\n", prop_name, ns, resource,
                m_cache{resource}{ns}{prop_name});
        }
        return m_cache{resource}{ns}{prop_name};
    }

    #! Returns all properties in all namespaces
    /** @return a hash as NS -> property -> value
    */
    *hash<string, hash<auto>> getAll(string resource) {
        AutoReadLock al(m_lock);
        if (debug) {
            printf("FileWebDavPropertyHandler::getAll(%y): %y\n", resource, m_cache{resource});
        }
        return m_cache{resource};
    }

    #! Returns all properties in the given namespaces
    /** @return a hash as property -> value
    */
    *hash<auto> getAllInNamespace(string resource, string ns) {
        AutoReadLock al(m_lock);
        if (debug) {
            printf("FileWebDavPropertyHandler::getAll(%y, %y): %y\n", resource, ns, m_cache{resource});
        }
        return m_cache{resource}{ns};
    }

    #! Sets a property value
    set(string resource, string ns = DavNs, string prop_name, auto value) {
        {
            AutoWriteLock al(m_lock);
            m_cache{resource}{ns}{prop_name} = value;
            dirty = True;
            if (debug) {
                printf("FileWebDavPropertyHandler::set() CACHE %y\n", m_cache);
            }
        }
        saveAsync();
    }

    #! Deletes one or more properties
    del(string resource, string ns = DavNs, list<string> prop_names) {
        {
            AutoWriteLock al(m_lock);
            delete m_cache{resource}{ns}{prop_names};
            dirty = True;
        }
        saveAsync();
    }

    #! Deletes a property
    del(string resource, string ns = DavNs, string prop_name) {
        {
            AutoWriteLock al(m_lock);
            delete m_cache{resource}{ns}{prop_name};
            dirty = True;
        }
        saveAsync();
    }

    #! Deletes all properties for the given resource
    delAll(string resource) {
        {
            AutoWriteLock al(m_lock);
            delete m_cache{resource};
            dirty = True;
        }
        saveAsync();
    }

    #! Copies all properties to another target URL
    /** A source without stored properties clears the target's properties.
        @param src_url the resource whose properties are copied
        @param target_url the resource whose property set is replaced
    */
    cp(string src_url, string target_url) {
        {
            AutoWriteLock al(m_lock);
            if (m_cache.hasKey(src_url)) {
                m_cache{target_url} = m_cache{src_url};
            } else {
                remove m_cache{target_url};
            }
            dirty = True;
        }
        saveAsync();
    }

    #! Moves properties from one target URL to another
    /** A source without stored properties clears the target's properties. Identical URLs leave properties intact.
        @param src_url the resource whose properties are moved
        @param target_url the resource whose property set is replaced
    */
    move(string src_url, string target_url) {
        if (src_url == target_url) {
            return;
        }
        {
            AutoWriteLock al(m_lock);
            if (m_cache.hasKey(src_url)) {
                m_cache{target_url} = m_cache{src_url};
            } else {
                remove m_cache{target_url};
            }
            delete m_cache{src_url};
            dirty = True;
        }
        saveAsync();
    }

    #! Forces an immediate save of properties to disk
    sync() {
        save();
    }

    #! Returns @ref True if the path names the properties file
    /** The real file is compared, so that a path through a symbolic link and, in a file system that ignores it, one
        with another case name the properties file too; a file with the same name in another directory does not

        @param path a normalized path in the local file system; the file does not have to exist

        @since %WebDavHandler 1.5
    */
    bool isOwnPath(string path) {
        if (*hash<StatInfo> own = hstat(props_file)) {
            *hash<StatInfo> info = hstat(path);
            return info && info.type != "DIRECTORY" && info.dev == own.dev && info.inode == own.inode;
        }
        # there is no properties file yet: its name must not be taken
        string name = basename(path);
        string own_name = basename(props_file);
        bool same_name = name == own_name;
        if (!same_name) {
            try {
                if (name.lwr() != own_name.lwr()) {
                    return False;
                }
            } catch (hash<ExceptionInfo> ex) {
                # a name that is not valid text
                if (ex.err != "INVALID-ENCODING") {
                    rethrow;
                }
                return False;
            }
        }
        string own_dir = FileWebDavPropertyHandler::getRealDir(props_file);
        return FileWebDavPropertyHandler::getRealDir(path) == own_dir
            && (same_name || (ignores_case ?? (ignores_case = ignoresCase(own_dir))));
    }

    #! Returns @ref True if names that differ only in case are the same name in the directory
    private bool ignoresCase(string dir) {
        string name = ".webdav-case-" + make_hex_string(get_random_bytes(10)).lwr();
        try {
            File f();
            f.open2(dir + "/" + name, O_CREAT | O_EXCL | O_WRONLY, 0600);
            on_exit unlink(dir + "/" + name);
            return exists hstat(dir + "/" + name.upr());
        } catch (hash<ExceptionInfo> ex) {
            # not known: the name is not used
            return True;
        }
    }

    #! Returns the directory of a path with symbolic links resolved; the directory does not have to exist
    private static string getRealDir(string path) {
        string dir = dirname(path);
        string rest;
        while (!is_dir(dir) && dirname(dir) != dir) {
            rest = "/" + basename(dir) + rest;
            dir = dirname(dir);
        }
        try {
            dir = realpath(dir);
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err != "REALPATH-ERROR") {
                rethrow;
            }
        }
        return normalize_dir(dir + rest);
    }

    #! Loads properties from the file
    private load() {
        AutoWriteLock al(m_lock);
        if (!is_file(props_file)) {
            m_cache = {};
            return;
        }

        try {
            string json_str = ReadOnlyFile::readTextFile(props_file);
            m_cache = parse_json(json_str);
            if (debug) {
                printf("FileWebDavPropertyHandler::load() loaded %d resources\n", m_cache.size());
            }
        } catch (hash<ExceptionInfo> ex) {
            # If we can't read the file, start with empty cache
            m_cache = {};
            if (debug) {
                printf("FileWebDavPropertyHandler::load() error: %s: %s\n", ex.err, ex.desc);
            }
        }
        dirty = False;
    }

    #! Saves properties to the file
    private save() {
        # Saving writes both the file and dirty state; concurrent saves must be exclusive.
        AutoWriteLock al(m_lock);
        if (!dirty) {
            return;
        }

        try {
            string json_str = make_json(m_cache, JGF_ADD_FORMATTING);
            File f();
            if (f.open(props_file, O_CREAT | O_TRUNC | O_WRONLY, 0644)) {
                throw "FILE-OPEN-ERROR", sprintf("Could not open %y for writing: %s", props_file, strerror());
            }
            f.write(json_str);
            dirty = False;
            if (debug) {
                printf("FileWebDavPropertyHandler::save() saved %d resources\n", m_cache.size());
            }
        } catch (hash<ExceptionInfo> ex) {
            if (debug) {
                printf("FileWebDavPropertyHandler::save() error: %s: %s\n", ex.err, ex.desc);
            }
        }
    }

    #! Asynchronously saves properties (debounced)
    private saveAsync() {
        # For simplicity, we save synchronously for now
        # A more sophisticated implementation could use a background thread with debouncing
        save();
    }
} # class FileWebDavPropertyHandler
} # namespace WebDavHandler
