# -*- mode: qore; indent-tabs-mode: nil -*-

/*  SaxWriteDataProvider.qc Copyright 2012 - 2026 Qore Technologies, s.r.o.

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

#! The main namespace for the SaxDataProvider module
public namespace SaxDataProvider {

#! Provides a data provider for writing XML files from records
/** Records are accumulated as child elements under a configurable root element.
    Call commit() or finishCreate() to write the XML once. Dropping the provider discards pending records.
    A supplied output stream stays open.
    The records stay in memory until the provider ends; trusted code can limit them with
    @ref DataProvider::AbstractDataProcessor::setKeepLimit() "setKeepLimit()".

    @since %SaxDataProvider 1.11
*/
public class SaxWriteDataProvider inherits DataProvider::AbstractDataProvider {
    public {
        #! Provider info
        const ProviderInfo = <DataProviderInfo>{
            "name": "saxwrite",
            "desc": "XML SAX data writer; writes records as XML elements to a file or stream",
            "type": "SaxWriteDataProvider",
            "supports_read": False,
            "supports_create": True,
            "supports_update": False,
            "supports_delete": False,
            "supports_request": False,
            "has_record": True,
            "constructor_options": ConstructorOptions,
        };

        #! Constructor options
        const ConstructorOptions = {
            "path": <DataProviderOptionInfo>{
                "display_name": "File path",
                "short_desc": "Path to output XML file",
                "type": AbstractDataProviderType::get(StringType),
                "desc": "The output file location; mutually exclusive with `stream`. "
                    "Resolved with a call to "
                    "`FileLocationHandler::getOutputStreamForLocation()`",
                "example_value": "/data/output.xml",
            },
            "stream": <DataProviderOptionInfo>{
                "display_name": "Output stream",
                "short_desc": "An output stream for XML data",
                "type": AbstractDataProviderType::get(new Type("OutputStream")),
                "desc": "An output stream for XML data; mutually exclusive with `path`",
            },
            "root_element_name": <DataProviderOptionInfo>{
                "display_name": "Root element name",
                "short_desc": "The name of the root XML element",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "The name of the root XML element that wraps all records",
                "default_value": "records",
                "example_value": "records",
            },
            "element_name": <DataProviderOptionInfo>{
                "display_name": "Record element name",
                "short_desc": "The name of each record XML element",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "The name of the XML element used for each record",
                "default_value": "record",
                "example_value": "record",
            },
            "encoding": <DataProviderOptionInfo>{
                "display_name": "Character encoding",
                "short_desc": "The character encoding for the output XML",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "The character encoding for the output XML",
                "default_value": "UTF-8",
            },
        };
    }

    private {
        #! options
        *string path;
        *OutputStream stream;
        string root_element_name;
        string element_name;
        string encoding;

        bool finished = False;
        *hash<ExceptionInfo> finish_error;

        #! accumulated records
        list<hash<auto>> records = ();
    }

    #! Creates the object from constructor options
    constructor(*hash<auto> options) {
        *hash<auto> copts = checkOptions("CONSTRUCTOR-ERROR", ConstructorOptions, options);
        if (exists copts.path && exists copts.stream) {
            error("CONSTRUCTOR-ERROR", "options `path` and `stream` are mutually exclusive; "
                "provide one or the other, not both");
        }
        path = copts.path;
        if (path) {
            # the location is the creator's: refused when the provider is created, before any record is taken, if
            # the creating code is restricted from a functional domain of the location's handler
            SaxWriteDataProvider::checkCreatorLocation(path);
        }
        stream = copts.stream;
        root_element_name = copts.root_element_name ?? "records";
        element_name = copts.element_name ?? "record";
        encoding = copts.encoding ?? "UTF-8";
    }

    #! Returns the object name
    string getName() {
        # the location is given with any password masked
        return path ? get_masked_url(path) : "saxwrite";
    }

    #! Refuses a location given when the provider is created if the creating code is restricted from a functional domain of its handler
    /** The handler of the location's scheme decides the domains, as when the location is written; the creating code is
        judged as by @ref Qore::SandboxManager::isCallerRestricted() "SandboxManager::isCallerRestricted()", so a
        provider that the host creates with its location and lends keeps it.

        @throw LOCATION-ERROR, PARSE-ERROR the options of the location cannot be parsed or are not literal values
        @throw PERMISSION-DENIED the creating code is restricted from a functional domain of the location's handler
    */
    private static checkCreatorLocation(string location) {
        # the scheme as FileLocationHandler reads it
        string scheme = (location =~ x/^([A-Za-z0-9_][A-Za-z0-9_+.-]*):\/\//)[0] ?? "file";
        AbstractFileLocationHandler handler;
        try {
            handler = FileLocationHandler::getHandler(scheme);
        } catch (hash<ExceptionInfo> ex) {
            if (ex.err == "SCHEME-ERROR") {
                # an unknown scheme is refused when the location is written
                return;
            }
            rethrow;
        }
        # the options at the end of the location, as FileLocationHandler takes them
        *hash<auto> opts = get_location_options(location);
        int dom = handler.getCallerDomains(scheme, opts);
        if (dom && SandboxManager::isCallerRestricted(dom)) {
            throw "PERMISSION-DENIED", sprintf("the `path` option cannot be used: the calling code is restricted from "
                "a functional domain of the handler of %y locations", scheme);
        }
    }

    #! Returns the description
    *string getDesc() {
        if (path) {
            return sprintf("XML writer for `%s`", get_masked_url(path));
        }
        if (stream) {
            return "XML writer for output stream";
        }
        return "XML writer";
    }

    #! Adds a record to the write buffer
    private *hash<auto> createRecordImpl(hash<auto> rec, *hash<auto> create_options) {
        if (finished) {
            throw "SAX-WRITE-ERROR", "writer has already finished";
        }
        if (keep_limited) {
            keepValue("sax-write", rec);
            on_error cancelKeptRecord();
            push records, rec;
            acceptKeptRecord();
            return rec;
        }
        push records, rec;
        return rec;
    }

    #! Complete a create operation through the standard data provider API
    private auto finishCreateImpl() {
        commit();
    }

    #! Writes accumulated records as XML to the output destination
    commit() {
        if (finish_error) {
            throw finish_error.err, finish_error.desc, finish_error.arg;
        }
        if (finished) {
            return;
        }
        binary data = getData();
        # An output failure may already have written bytes. Never replay them.
        finished = True;
        try {
            if (path) {
                OutputStreamWrapper os = FileLocationHandler::getOutputStreamForLocation(path);
                ProviderOutputStream::writeAll(os, data);
            } else if (stream) {
                stream.write(data);
            }
        } catch (hash<ExceptionInfo> ex) {
            finish_error = ex;
            rethrow;
        }
    }

    #! Returns the accumulated XML as binary data
    binary getData() {
        # an element name is written as it is, and a name with a NUL character cannot be a key; make_xml() refuses
        # other characters that XML cannot contain the same way
        foreach string name in ((root_element_name, element_name)) {
            if (name.contains(chr(0))) {
                throw "MAKE-XML-ERROR", sprintf("element %s: U+0000 is not an XML 1.0 character", name);
            }
        }
        hash<auto> xml_hash = {
            root_element_name: {element_name: records},
        };
        return binary(make_xml(xml_hash, XGF_ADD_FORMATTING));
    }

    #! Returns data provider static info
    private hash<DataProviderInfo> getStaticInfoImpl() {
        return ProviderInfo;
    }
}

}
