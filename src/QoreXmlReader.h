/* -*- mode: c++; indent-tabs-mode: nil -*- */
/*
    QoreXmlReader.h

    Qore Programming Language

    Copyright (C) 2003 - 2026 Qore Technologies, s.r.o.

    This library is free software; you can redistribute it and/or
    modify it under the terms of the GNU Lesser General Public
    License as published by the Free Software Foundation; either
    version 2.1 of the License, or (at your option) any later version.

    This library is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
    Lesser General Public License for more details.

    You should have received a copy of the GNU Lesser General Public
    License along with this library; if not, write to the Free Software
    Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
*/

#ifndef _QORE_QOREXMLREADER_H
#define _QORE_QOREXMLREADER_H

#include <libxml/xmlreader.h>

#include "qore/InputStream.h"
#include "qore/QoreSandboxManager.h"

#include "qore-xml-module.h"
#include "QoreXmlDoc.h"
#include "QC_AbstractXmlIoInputCallback.h"

#include <errno.h>
#include <limits>
#include <memory>

// FIXME: need to make error reporting consistent and set ExceptionSink for each call, not in constructor and then fix ql_xml.cc and adjust QC_XmlReader.cc

class XmlIoInputCallbackHelper {
public:
    DLLLOCAL XmlIoInputCallbackHelper(const QoreHashNode* opts, ExceptionSink* xs)
            : previous(xml_io_callback), xsink(xs) {
        xml_io_callback = nullptr;
        bool found = false;
        QoreValue value = opts->getKeyValueExistence("xml_input_io", found);
        if (!found) {
            return;
        }
        if (value.getType() != NT_OBJECT) {
            xsink->raiseException("XMLREADER-XSD-ERROR", "expecting an AbstractXmlIoInputCallback object with "
                "option 'xml_input_io'; got type '%s' instead", value.getTypeName());
            return;
        }
        const QoreObject* object = value.get<const QoreObject>();
        xml_io_callback = static_cast<AbstractXmlIoInputCallback*>(
            object->getReferencedPrivateData(CID_ABSTRACTXMLIOINPUTCALLBACK, xsink));
        if (!*xsink && !xml_io_callback) {
            xsink->raiseException("XMLREADER-XSD-ERROR", "expecting an AbstractXmlIoInputCallback object with "
                "option 'xml_input_io'; got class '%s' instead", object->getClassName());
        }
    }

    DLLLOCAL ~XmlIoInputCallbackHelper() {
        AbstractXmlIoInputCallback* current = xml_io_callback;
        xml_io_callback = previous;
        if (current) {
            current->deref(xsink);
        }
    }

private:
    AbstractXmlIoInputCallback* previous;
    ExceptionSink* xsink;

};

class QoreXmlReader {
protected:
    xmlTextReader* reader = nullptr;
    const QoreString* xml = nullptr;
#ifdef HAVE_XMLTEXTREADERRELAXNGSETSCHEMA
    // the RelaxNG schema that validates the document; the reader uses it until it is freed
    std::unique_ptr<QoreXmlRelaxNGContext> rng_schema;
#endif
    ExceptionSink* xs = nullptr;
    int fd = -1;
    ReferenceHolder<InputStream> inputStream;
#ifdef HAVE_XMLTEXTREADERSETSCHEMA
    // Each text reader gets its own validation state. Keep the resolved schema alive across
    // reader replacement and iterator copies without retaining a Qore callback or options hash.
    std::shared_ptr<QoreXmlSchemaContext> reader_schema;
#endif
    bool tree_reader = false;
    bool schema_attachment_failed = false;

    static void qore_xml_error_func(QoreXmlReader* xr, const char* msg, xmlParserSeverities severity, xmlTextReaderLocatorPtr locator) {
        if (severity == XML_PARSER_SEVERITY_VALIDITY_WARNING
            || severity == XML_PARSER_SEVERITY_WARNING) {
            printd(1, "XML parser warning: %s\n", msg);
            return;
        }
        if (!xr->xs)
            return;
        if (*(xr->xs))
            return;
        // libxml2 gives its messages in UTF-8; they can quote names and text from the document (qore#8683)
        QoreStringNode* desc = new QoreStringNode(msg, QCS_UTF8);
        desc->chomp();
        xr->xs->raiseException("PARSE-XML-EXCEPTION", desc);
    }

    static int streamReadCallback(void* context, char* buffer, int len) {
        QoreXmlReader *xmlReader = static_cast<QoreXmlReader*>(context);
        // the stream belongs to one thread
        if (!xmlReader->inputStream->check(xmlReader->xs)) {
            return -1;
        }
        int64 i = xmlReader->inputStream->read(buffer, len, xmlReader->xs);
        if (*xmlReader->xs) {
            return -1;
        }
        if (i < 0 || i > len) {
            xmlReader->xs->raiseException("INPUT-STREAM-ERROR", "the read() method of the input stream returned " QLLD
                " bytes with a limit of %d", i, len);
            return -1;
        }
        return static_cast<int>(i);
    }

    static int streamCloseCallback(void* context) {
        return 0;
    }

    DLLLOCAL QoreValue getXmlData(ExceptionSink* xsink, const QoreEncoding* data_ccsid, int pflags = XPF_NONE, int min_depth = -1);

    DLLLOCAL void init(const char* enc, int options, const QoreHashNode* opts, ExceptionSink* xsink) {
        assert(!xml);
        assert(!reader);
        xs = xsink;
        reader = xmlReaderForIO(streamReadCallback, streamCloseCallback, this, 0, enc, options);
        if (!reader) {
            xsink->raiseException("XML-READER-ERROR", "could not create XML reader");
            return;
        }

        xmlTextReaderSetErrorHandler(reader, (xmlTextReaderErrorFunc)qore_xml_error_func, this);
#if LIBXML_VERSION >= 21400
        // refuse external entities instead of loading or dropping them
        xmlTextReaderSetResourceLoader(reader, qore_xml_document_resource_loader, nullptr);
#endif

        if (opts)
            processOpts(opts, xsink);
        //printd(5, "QoreXmlReader::init() valid: %d\n", isValid());
    }

    DLLLOCAL void init(const QoreString* n_xml, int options, const QoreHashNode* opts, ExceptionSink* xsink) {
        assert(!xml);
        assert(!reader);
        xml = n_xml;

        assert(xml->getEncoding() == QCS_UTF8);
        if (xml->size() > static_cast<size_t>(std::numeric_limits<int>::max())) {
            xsink->raiseException("XML-READER-ERROR", "XML string exceeds the parser's input size limit");
            return;
        }
        // The caller has already converted the Qore string to UTF-8. Its XML
        // declaration may still name the original encoding and must not decode it again.
        // Use the explicit length so embedded NULs are rejected instead of truncating input.
        reader = xmlReaderForMemory(xml->getBuffer(), static_cast<int>(xml->size()), nullptr, "UTF-8", options);
        if (!reader) {
            xsink->raiseException("XML-READER-ERROR", "could not create XML reader");
            return;
        }

        xmlTextReaderSetErrorHandler(reader, (xmlTextReaderErrorFunc)qore_xml_error_func, this);
#if LIBXML_VERSION >= 21400
        // refuse external entities instead of loading or dropping them
        xmlTextReaderSetResourceLoader(reader, qore_xml_document_resource_loader, nullptr);
#endif
        //printd(5, "QoreXmlReader::init() xml size: %d opts: %p reader: %p set error handler; options: %d\n", (int)xml->size(), opts, reader, options);

        if (opts)
            processOpts(opts, xsink);
    }

    DLLLOCAL void processOpts(const QoreHashNode* opts, ExceptionSink* xsink);

    DLLLOCAL void init(xmlDocPtr doc, ExceptionSink* xsink) {
        assert(!xml);
        assert(!reader);
        tree_reader = true;
        reader = xmlReaderWalker(doc);
        if (!reader) {
            xsink->raiseException("XML-READER-ERROR", "could not create XML reader");
            return;
        }
        // the following call causes a crash - I guess the document has already been parsed anyway
        //xmlTextReaderSetErrorHandler(reader, (xmlTextReaderErrorFunc)qore_xml_error_func, xsink);
    }

    DLLLOCAL void init(ExceptionSink* xsink, const char* fn, const char* encoding, int options, const QoreHashNode* opts = nullptr) {
        assert(!xml);
        assert(!reader);
        assert(fd == -1);

        // Check filesystem security before opening file
        QoreSandboxManagerHelper smh(QoreSandboxManagerHelper::Policy);
        if (smh && !smh->checkFilesystemAccess(fn, QSEC_READ, xsink)) {
            return;  // Exception already raised: FILESYSTEM-ACCESS-DENIED
        }

        fd = open(fn, O_RDONLY);
        if (fd < 0) {
            reader = 0;
            xsink->raiseErrnoException("XML-READER-ERROR", errno, "could not open '%s' for reading", fn);
            return;
        }

        reader = xmlReaderForFd(fd, 0, encoding, options);
        if (!reader) {
            close(fd);
            fd = -1;
            xsink->raiseException("XML-READER-ERROR", "could not create XML reader");
            return;
        }

        xmlTextReaderSetErrorHandler(reader, (xmlTextReaderErrorFunc)qore_xml_error_func, this);
#if LIBXML_VERSION >= 21400
        // refuse external entities instead of loading or dropping them
        xmlTextReaderSetResourceLoader(reader, qore_xml_document_resource_loader, nullptr);
#endif
        //printd(5, "QoreXmlReader::init() opts: %p reader: %p set error handler\n", opts, reader);

        if (opts)
            processOpts(opts, xsink);
    }

    DLLLOCAL int do_int_rv(int rc, ExceptionSink* xsink) {
        if (rc == -1 && !*xsink)
            xsink->raiseExceptionArg("PARSE-XML-EXCEPTION", xml ? new QoreStringNode(*xml) : 0, "error parsing XML string");
        return rc;
    }

    DLLLOCAL QoreXmlReader(ExceptionSink* xsink, InputStream *is, const char* enc, int options, const QoreHashNode* opts) : inputStream(is, xsink) {
        init(enc, options, opts, xsink);
    }

    DLLLOCAL QoreXmlReader(ExceptionSink* xsink, const QoreString* n_xml, int options, const QoreHashNode* opts = nullptr) : inputStream(xsink) {
        init(n_xml, options, opts, xsink);
    }

    DLLLOCAL QoreXmlReader(ExceptionSink* xsink, xmlDocPtr doc) : inputStream(xsink) {
        init(doc, xsink);
    }

    DLLLOCAL QoreXmlReader(ExceptionSink* xsink, const QoreString* n_xml, int options, xmlDocPtr doc, const char* fn, const char* enc) : inputStream(xsink) {
        if (fn)
            init(xsink, fn, enc, options);
        else
            init(xsink, n_xml, options, doc);
    }

    DLLLOCAL QoreXmlReader(ExceptionSink* xsink, const char* fn, const char* encoding, int options, const QoreHashNode* opts) : inputStream(xsink) {
        init(xsink, fn, encoding, options, opts);
    }

    DLLLOCAL void reset(ExceptionSink* xsink, const QoreString* n_xml, int options, xmlDocPtr doc) {
        reset();
        init(xsink, n_xml, options, doc);
        attachReaderSchema(xsink);
    }

    DLLLOCAL void reset(ExceptionSink* xsink, const char* fn, const char* enc, int options) {
        reset();
        init(xsink, fn, enc, options);
        attachReaderSchema(xsink);
    }

    DLLLOCAL void init(ExceptionSink* xsink, const QoreString* n_xml, int options, xmlDocPtr doc) {
        assert(!xs);

        if (n_xml) {
            assert(!doc);
            init(n_xml, options, nullptr, xsink);
        } else {
            assert(!n_xml);
            init(doc, xsink);
        }
    }

    DLLLOCAL void attachReaderSchema(ExceptionSink* xsink) {
#ifdef HAVE_XMLTEXTREADERSETSCHEMA
        if (reader_schema && reader && !*xsink) {
            setExceptionContext(xsink);
            if (setSchema(reader_schema->getSchema()) < 0 && !*xsink) {
                xsink->raiseException("XMLREADER-XSD-ERROR", "could not attach the compiled XSD schema to the reader");
            }
        }
#endif
    }

    DLLLOCAL void reset() {
        if (reader) {
            xmlFreeTextReader(reader);
            reader = nullptr;
        }
#ifdef HAVE_XMLTEXTREADERRELAXNGSETSCHEMA
        // the RelaxNG schema must outlive the reader that uses it
        rng_schema.reset();
#endif
        // The exception context belongs to the previous read, not the next reader.
        xs = nullptr;
        tree_reader = false;
        schema_attachment_failed = false;
        if (fd >= 0) {
            close(fd);
            fd = -1;
        }
        if (xml)
            xml = nullptr;
    }

public:
    enum class SchemaSource { Location, Text };

    DLLLOCAL QoreXmlReader(const QoreString* n_xml, int options, ExceptionSink* xsink) : xs(xsink), inputStream(xsink) {
        init(n_xml, options, nullptr, xsink);
    }

    DLLLOCAL QoreXmlReader(xmlDocPtr doc, ExceptionSink* xsink) : xs(xsink), inputStream(xsink) {
        init(doc, xsink);
    }

    DLLLOCAL ~QoreXmlReader() {
        reset();
    }

    DLLLOCAL operator bool() const {
        return reader != 0;
    }

    DLLLOCAL void setExceptionContext(ExceptionSink* xsink) {
        if (xs != xsink)
            xs = xsink;
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int read(ExceptionSink* xsink) {
        setExceptionContext(xsink);

        // Check for interrupt before reading
        if (qore_check_cancel(xsink, "XML parsing")) {
            return -1;
        }

        int rc = read();
        if (rc == -1) {
            if (!*xsink) {
                xsink->raiseExceptionArg("PARSE-XML-EXCEPTION", xml ? new QoreStringNode(*xml) : 0, "cannot parse XML string");
            }
        }
        // Schema callbacks can reject a value while libxml2 still returns a
        // node or ordinary EOF. Conversion must retain ownership on that path.
        return *xsink ? -1 : rc;
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int read(const char* info, ExceptionSink* xsink) {
        setExceptionContext(xsink);

        // Check for interrupt before reading
        if (qore_check_cancel(xsink, "XML parsing")) {
            return -1;
        }

        int rc = read();
        if (rc == -1) {
            if (!*xsink)
                xsink->raiseExceptionArg("PARSE-XML-EXCEPTION", xml ? new QoreStringNode(*xml) : 0, "cannot parse XML string: %s", info);
        }
        return rc;
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int read() {
        // An allocation/attachment failure must not permit an unvalidated read.
        return schema_attachment_failed ? -1 : xmlTextReaderRead(reader);
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int readSkipWhitespace() {
        int rc;
        while (true) {
            rc = read();
            if (rc != 1)
                break;
            int nt = xmlTextReaderNodeType(reader);
            if (nt != XML_READER_TYPE_SIGNIFICANT_WHITESPACE)
                break;
        }
        return rc;
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int readSkipWhitespace(ExceptionSink* xsink) {
        int rc;
        while (true) {
            rc = read(xsink);
            if (rc != 1)
                break;
            int nt = xmlTextReaderNodeType(reader);
            if (nt != XML_READER_TYPE_SIGNIFICANT_WHITESPACE)
                break;
            // Check for interrupt periodically during whitespace skipping
            if (qore_check_cancel(xsink, "XML parsing")) {
                return -1;
            }
        }
        return rc;
    }

    // returns 1 = OK, 0 = no more nodes to read, -1 = error
    DLLLOCAL int readSkipWhitespace(const char* info, ExceptionSink* xsink) {
        int rc;
        while (true) {
            rc = read(info, xsink);
            if (rc != 1)
                break;
            int nt = xmlTextReaderNodeType(reader);
            if (nt != XML_READER_TYPE_SIGNIFICANT_WHITESPACE)
                break;
            // Check for interrupt periodically during whitespace skipping
            if (qore_check_cancel(xsink, "XML parsing")) {
                return -1;
            }
        }
        return rc;
    }

    DLLLOCAL int nodeType() {
        return xmlTextReaderNodeType(reader);
    }

    // gets the node type but skips whitespace
    DLLLOCAL int nodeTypeSkipWhitespace() {
        int nt;
        while (true) {
            nt = xmlTextReaderNodeType(reader);
            if (nt != XML_READER_TYPE_SIGNIFICANT_WHITESPACE)
                break;

            // get next element
            if (read() != 1)
                return -1;
        }
        return nt;
    }

    DLLLOCAL int depth() {
        return xmlTextReaderDepth(reader);
    }

    DLLLOCAL const char* constName() {
        return (const char*)xmlTextReaderConstName(reader);
    }

    DLLLOCAL const char* constValue() {
        return (const char*)xmlTextReaderConstValue(reader);
    }

    DLLLOCAL bool hasAttributes() {
        return xmlTextReaderHasAttributes(reader) == 1;
    }

    DLLLOCAL bool hasValue() {
        return xmlTextReaderHasValue(reader) == 1;
    }

    DLLLOCAL bool isDefault() {
        return xmlTextReaderIsDefault(reader) == 1;
    }

    DLLLOCAL bool isEmptyElement() {
        return xmlTextReaderIsEmptyElement(reader) == 1;
    }

    DLLLOCAL bool isNamespaceDecl() {
#ifdef HAVE_XMLTEXTREADERISNAMESPACEDECL
        return xmlTextReaderIsNamespaceDecl(reader) == 1;
#else
        xmlNodePtr node = xmlTextReaderCurrentNode(reader);
        if (!node)
            return false;

        return node->type == XML_NAMESPACE_DECL ? true : false;
#endif
    }

    DLLLOCAL bool isValid() const {
        return xmlTextReaderIsValid(reader) == 1;
    }

    DLLLOCAL bool isError() {
        return xmlTextReaderIsValid(reader) < 0;
    }

    DLLLOCAL int moveToNextAttribute(ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToNextAttribute(reader), xsink);
    }

    DLLLOCAL QoreStringNode* getValue(const QoreEncoding* id, ExceptionSink* xsink) {
        if (id == QCS_UTF8)
            return new QoreStringNode(constValue(), QCS_UTF8);

        return QoreStringNode::createAndConvertEncoding(constValue(), QCS_UTF8, id, xsink);
    }

#ifdef HAVE_XMLTEXTREADERSETSCHEMA
    DLLLOCAL int setSchema(xmlSchemaPtr schema) {
        //printd(5, "QoreXmlReader::setSchema() reader: %p schema: %p\n", reader, schema);
        int status = xmlTextReaderSetSchema(reader, schema);
        schema_attachment_failed = status < 0;
        return status;
    }
#endif

#ifdef HAVE_XMLTEXTREADERRELAXNGSETSCHEMA
    DLLLOCAL int setRelaxNG(xmlRelaxNGPtr schema) {
        return xmlTextReaderRelaxNGSetSchema(reader, schema);
    }
#endif

    DLLLOCAL int attributeCount() {
        return xmlTextReaderAttributeCount(reader);
    }

    DLLLOCAL const char* baseUri() {
        return (const char*)xmlTextReaderConstBaseUri(reader);
    }

#ifdef HAVE_XMLTEXTREADERBYTECONSUMED
    DLLLOCAL int64 bytesConsumed() {
        return xmlTextReaderByteConsumed(reader);
    }
#endif

    DLLLOCAL const char* encoding() {
        return (const char*)xmlTextReaderConstEncoding(reader);
    }

    DLLLOCAL const char* localName() {
        return (const char*)xmlTextReaderConstLocalName(reader);
    }

    DLLLOCAL const char* namespaceUri() {
        return (const char*)xmlTextReaderConstNamespaceUri(reader);
    }

    DLLLOCAL const char* prefix() {
        return (const char*)xmlTextReaderConstPrefix(reader);
    }

    DLLLOCAL const char* xmlLang() {
        return (const char*)xmlTextReaderConstXmlLang(reader);
    }

    DLLLOCAL const char* xmlVersion() {
        return (const char*)xmlTextReaderConstXmlVersion(reader);
    }

    DLLLOCAL QoreStringNode* getAttribute(const char* attr) {
        return doString(xmlTextReaderGetAttribute(reader, (xmlChar*)attr));
    }

    DLLLOCAL QoreStringNode* getAttributeOffset(int offset) {
        return doString(xmlTextReaderGetAttributeNo(reader, offset));
    }

    DLLLOCAL QoreStringNode* getAttributeNs(const char* lname, const char* ns) {
        return doString(xmlTextReaderGetAttributeNs(reader, (const xmlChar*)lname, (const xmlChar*)ns));
    }

#ifdef HAVE_XMLTEXTREADERGETPARSERCOLUMNNUMBER
    DLLLOCAL int getParserColumnNumber() {
        return xmlTextReaderGetParserColumnNumber(reader);
    }
#endif

#ifdef HAVE_XMLTEXTREADERGETPARSERLINENUMBER
    DLLLOCAL int getParserLineNumber() {
        return xmlTextReaderGetParserLineNumber(reader);
    }
#endif

    DLLLOCAL QoreStringNode* lookupNamespace(const char* prefix) {
        return doString(xmlTextReaderLookupNamespace(reader, (xmlChar*)prefix));
    }

    DLLLOCAL int moveToAttribute(const char* attr, ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToAttribute(reader, (xmlChar*)attr), xsink);
    }

    DLLLOCAL int moveToAttributeOffset(int offset, ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToAttributeNo(reader, offset), xsink);
    }

    DLLLOCAL int moveToAttributeNs(const char* lname, const char* ns, ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToAttributeNs(reader, (const xmlChar*)lname, (const xmlChar*)ns), xsink);
    }

    DLLLOCAL int moveToElement(ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToElement(reader), xsink);
    }

    DLLLOCAL int moveToFirstAttribute(ExceptionSink* xsink) {
        return do_int_rv(xmlTextReaderMoveToFirstAttribute(reader), xsink);
    }

    DLLLOCAL int next(ExceptionSink* xsink) {
        setExceptionContext(xsink);
        int rc = xmlTextReaderNext(reader);
        if (rc == -1 && !*xsink)
            xsink->raiseException("PARSE-XML-EXCEPTION", "error parsing XML string");
        return rc;
    }

    /*
    // only implemented for readers build on a document
    DLLLOCAL int nextSibling() {
        return xmlTextReaderNextSibling(reader);
    }
    */

    DLLLOCAL QoreStringNode* getInnerXml(ExceptionSink* xsink) {
        setExceptionContext(xsink);
        return doString(xmlTextReaderReadInnerXml(reader));
    }

    DLLLOCAL QoreStringNode* getOuterXml(ExceptionSink* xsink) {
        setExceptionContext(xsink);
        xmlChar* str = xmlTextReaderReadOuterXml(reader);
        return doString(str);
        //return doString(xmlTextReaderReadOuterXml(reader));
    }

#ifdef HAVE_XMLTEXTREADERRELAXNGSETSCHEMA
    //! parses the RelaxNG schema text from memory and attaches it to validate the document while it is read
    DLLLOCAL void relaxNGValidate(const QoreString& rng, ExceptionSink* xsink);
#endif

#ifdef HAVE_XMLTEXTREADERSETSCHEMA
    DLLLOCAL void schemaValidate(const QoreString& xsd, SchemaSource source, ExceptionSink* xsink);
#endif

    DLLLOCAL QoreHashNode* parseXmlData(const QoreEncoding* data_ccsid, int pflags, ExceptionSink* xsink);

    // Returns an owned scalar/hash/NOTHING value from the current reader scope.
    DLLLOCAL QoreValue parseXmlValue(const QoreEncoding* data_ccsid, int pflags, ExceptionSink* xsink);
};

#endif
