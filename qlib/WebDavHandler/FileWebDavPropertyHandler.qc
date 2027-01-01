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

    A file that cannot be read, or that has no properties in JSON format, is never written: the error is logged, and
    the properties are kept in memory only until the handler is created again with a file that can be read.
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

        #! The error if the properties file is there but could not be read: it is not written then
        *string load_error;

        #! The logger for errors
        *Logger logger;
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
        # the file stays the same one if a symbolic link in its path is replaced or removed later
        props_file = FileWebDavPropertyHandler::getRealDir(props_file) + "/" + basename(props_file);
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
        string own_path = props_file;
        if (*hash<StatInfo> own = getFileInfo(props_file)) {
            *hash<StatInfo> info = getFileInfo(path);
            if (!info || info.type == "DIRECTORY" || info.dev != own.dev) {
                return False;
            }
            if (own.inode) {
                return info.inode == own.inode;
            }
            # no file numbers: only the paths can be compared, without links
            own_path = realpath(props_file);
            path = realpath(path);
        }
        # without file numbers, or if there is no properties file yet: its name must not be taken
        if (!FileWebDavPropertyHandler::sameIgnoringCase(basename(path), basename(own_path))) {
            return False;
        }
        string own_dir = FileWebDavPropertyHandler::getRealDir(own_path);
        string dir = FileWebDavPropertyHandler::getRealDir(path);
        return (dir == own_dir && basename(path) == basename(own_path))
            || (FileWebDavPropertyHandler::sameIgnoringCase(dir, own_dir) && sameNames(own_dir));
    }

    #! Sets the logger for errors with the properties file
    /** An error that happened when the file was read is logged

        @param logger the logger

        @since %WebDavHandler 1.5
    */
    setLogger(Logger logger) {
        AutoWriteLock al(m_lock);
        self.logger = logger;
        if (load_error) {
            logError("WebDAV properties file %y cannot be read and is not written: %s", props_file, load_error);
        }
    }

    #! Returns information on a file, or @ref nothing if it does not exist
    private *hash<StatInfo> getFileInfo(string path) {
        return hstat(path);
    }

    #! Returns @ref True if the texts are equal or differ only in case; one that is not valid text has no case
    private static bool sameIgnoringCase(string a, string b) {
        if (a == b) {
            return True;
        }
        try {
            return a.lwr() == b.lwr();
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err != "INVALID-ENCODING") {
                rethrow;
            }
            return False;
        }
    }

    #! Returns @ref True if names that differ only in case must be taken as the same name in the directory
    private bool sameNames(string dir) {
        if (!exists ignores_case) {
            # only an answer of the file system is kept
            *bool rv = ignoresCase(dir);
            if (!exists rv) {
                # not known: the name is not used
                return True;
            }
            ignores_case = rv;
        }
        return ignores_case;
    }

    #! Returns @ref True if names that differ only in case are the same name in the directory
    /** @return @ref nothing if the file system could not be asked
    */
    private *bool ignoresCase(string dir) {
        string name = ".webdav-case-" + make_hex_string(get_random_bytes(10)).lwr();
        try {
            File f();
            f.open2(dir + "/" + name, O_CREAT | O_EXCL | O_WRONLY, 0600);
            on_exit unlink(dir + "/" + name);
            return exists hstat(dir + "/" + name.upr());
        } catch (hash<ExceptionInfo> ex) {
            return;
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
            # an empty file has no properties
            hash<string, hash<string, hash<auto>>> cache();
            if (json_str != "") {
                cache = parse_json(json_str);
            }
            m_cache = cache;
            if (debug) {
                printf("FileWebDavPropertyHandler::load() loaded %d resources\n", m_cache.size());
            }
        } catch (hash<ExceptionInfo> ex) {
            # the file is not written, so that what it has is not lost
            load_error = ex.err + ": " + ex.desc;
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
        if (load_error) {
            logError("WebDAV properties not saved: %y could not be read: %s", props_file, load_error);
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
            logError("WebDAV properties not saved in %y: %s: %s", props_file, ex.err, ex.desc);
            if (debug) {
                printf("FileWebDavPropertyHandler::save() error: %s: %s\n", ex.err, ex.desc);
            }
        }
    }

    #! Logs an error if there is a logger
    private logError(string fmt) {
        if (logger) {
            logger.logArgs(LoggerLevel::ERROR, fmt, argv);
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
