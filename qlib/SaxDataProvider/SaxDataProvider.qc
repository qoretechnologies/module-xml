# -*- mode: qore; indent-tabs-mode: nil -*-
# Qore SaxDataProvider class definition

/*  SaxDataProvider.qc Copyright 2012 - 2026 Qore Technologies, s.r.o.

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
#! Provides a data provider for reading XML files
/** Supports generic record search operators and options

    @note If the SAX iterator does not return a hash for each iteration, then this data provider will return A
    hash with the deserialized XML data returned in the \c data key

    A search of a supplied stream from another thread raises \c ITERATOR-THREAD-ERROR and leaves the
    stream available for the thread that created the provider.
*/
public class SaxDataProvider inherits DataProvider::AbstractDataProvider {
    public {
        #! Provider info
        const ProviderInfo = <DataProviderInfo>{
            "type": "SaxDataProvider",
            "supports_read": True,
            "has_record": True,
            "supports_search_expressions": True,
            "constructor_options": ConstructorOptions,
            "search_options": GenericRecordSearchOptions,
            "expressions": AbstractDataProvider::GenericExpressions,
        };

        #! Constructor options
        const ConstructorOptions = {
            "location": <DataProviderOptionInfo>{
                "display_name": "XML location",
                "short_desc": "The location of the XML data to parse",
                "type": AbstractDataProviderType::get(StringType),
                "desc": "The location of the XML data; mutually exclusive with `stream`. "
                    "Resolved with a call to "
                    "`FileLocationHandler::getBinaryStreamFromLocation()`",
                "example_value": "/data/records.xml",
            },
            "stream": <DataProviderOptionInfo>{
                "display_name": "Input stream",
                "short_desc": "An input stream for XML data",
                "type": AbstractDataProviderType::get(new Type("InputStream")),
                "desc": "An input stream for XML data; mutually exclusive with `location`",
            },
            "element_name": <DataProviderOptionInfo>{
                "display_name": "Element name",
                "short_desc": "The name of the element to iterate",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "The name of the XML element to iterate; each matching element is returned as a record",
                "required": True,
                "example_value": "record",
            },
            "encoding": <DataProviderOptionInfo>{
                "display_name": "Character encoding",
                "short_desc": "The character encoding of the data",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "The character encoding of the data at `location` or in `stream`",
            },
            "xsd": <DataProviderOptionInfo>{
                "display_name": "XML schema definition",
                "short_desc": "An XSD string to use to validate the input XML",
                "type": AbstractDataProviderTypeMap."string",
                "desc": "An XSD string to validate the input XML",
            },
        };

        #! XML iteration option list
        const CsvIterationOptionList = keys (ConstructorOptions - ("path", "stream"));
    }

    private {
        # Each location search opens its own parser. A supplied stream belongs to one search.
        *code new_iterator;
        *SaxIteratorWrapper stream_iterator;
        int stream_tid;

        #! the source location
        string location;
    }

    #! Creates the object from constructor options
    constructor(*hash<auto> options) {
        *hash<auto> copts = checkOptions("CONSTRUCTOR-ERROR", ConstructorOptions, options);
        if (copts.location) {
            if (copts.stream) {
                error("CONSTRUCTOR-ERROR", "cannot provide both \"stream\" and \"location\" options; use either one "
                    "or the other");
            }
            location = copts.location;
            UrlParseMode creator_url_mode = get_url_parse_mode();
            new_iterator = SaxIteratorWrapper sub () {
                InputStream input = call_with_url_parse_mode_floor(creator_url_mode, InputStream sub () {
                    return FileLocationHandler::getBinaryStreamFromLocation(copts.location);
                });
                return new SaxIteratorWrapper(new InputStreamSaxIterator(input, copts.element_name, copts.encoding));
            };
            # Check that the location can be opened at construction, as before.
            new_iterator();
            return;
        }
        if (copts.stream) {
            stream_tid = gettid();
            stream_iterator = new SaxIteratorWrapper(new InputStreamSaxIterator(copts.stream, copts.element_name,
                copts.encoding));
            return;
        }
        new_iterator = SaxIteratorWrapper sub () {
            return new SaxIteratorWrapper(new InputStreamSaxIterator(new StringInputStream(""), copts.element_name));
        };
        new_iterator();
    }

    private synchronized SaxIteratorWrapper takeStreamIterator() {
        if (!stream_iterator) {
            throw "SAXDATAPROVIDER-ERROR", "an XML input stream can be searched only once";
        }
        # Refuse a foreign thread before handing out the owner's only iterator.
        if (gettid() != stream_tid) {
            throw "ITERATOR-THREAD-ERROR", "the stream must be searched in the thread that created the provider";
        }
        return remove stream_iterator;
    }

    private DefaultRecordIterator getSearchRecordIterator(auto where_cond, *hash<auto> search_options) {
        SaxIteratorWrapper input = new_iterator ? new_iterator() : takeStreamIterator();
        return new DefaultRecordIterator(input, where_cond, search_options, getRecordType());
    }

    #! Returns the object name
    string getName() {
        # the location is given with any password masked
        return location ? get_masked_url(location) : sprintf("stream %s", self.uniqueHash());
    }

    #! Returns an iterator for zero or more records matching the search options
    /** @param where_cond the search criteria
        @param search_options the search options after processing by validateSearchOptions()
    */
    private AbstractDataProviderRecordIterator searchRecordsImpl(*hash<auto> where_cond, *hash<auto> search_options) {
        return getSearchRecordIterator(where_cond, search_options);
    }

    #! Returns an iterator for zero or more records matching the search options
    /** @param where_cond the search criteria
        @param search_options the search options after processing by validateSearchOptions()
    */
    private AbstractDataProviderRecordIterator searchRecordsImpl(*hash<DataProviderExpression> where_cond,
            *hash<auto> search_options) {
        return getSearchRecordIterator(where_cond, search_options);
    }

    #! Returns the description of the record type, if any
    private *hash<string, AbstractDataField> getRecordTypeImpl(*hash<auto> search_options) {
    }

    #! Returns data provider static info
    private hash<DataProviderInfo> getStaticInfoImpl() {
        return ProviderInfo;
    }
}
}

# private namespace
namespace Priv {
class SaxIteratorWrapper inherits AbstractIterator {
    private {
        SaxIterator i;
    }

    constructor(SaxIterator i) {
        self.i = i;
    }

    bool next() {
        return i.next();
    }

    hash<auto> getValue() {
        auto rv = i.getValue();
        return rv.typeCode() == NT_HASH
            ? rv
            : {"data": rv};
    }

    bool valid() {
        return i.valid();
    }
}
}
