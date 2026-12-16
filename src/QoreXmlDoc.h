/* -*- mode: c++; indent-tabs-mode: nil -*- */
/*
 QoreXmlDoc.h

 Qore Programming Language

 Copyright 2003 - 2026 Qore Technologies, s.r.o.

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

#ifndef _QORE_QOREXMLDOC_H

#define _QORE_QOREXMLDOC_H

#if (defined _WIN32 || defined __WIN32__) && ! defined __CYGWIN__
#define LIBXML_STATIC 1
#endif

#include <libxml/parser.h>
#include <memory>
#include <libxml/HTMLparser.h>

#define XML_PARSE_NOBLANKS 0

// There hardcoded node size limits since libxml2 2.7.3. The XML_PARSE_HUGE
// switches off those limits and restores unlimited size behavior like before.
#if LIBXML_VERSION >= 20703
#define QORE_XML_PARSER_OPTIONS_ADDONS | XML_PARSE_HUGE
#else
#define QORE_XML_PARSER_OPTIONS_ADDONS
#endif

// XML 1.0 section 4.4.3: the replacement text of internal parsed entities is included, and libxml2's entity
// amplification limit, which XML_PARSE_HUGE does not lift, bounds the expansion. Document parsers and readers use
// qore_xml_document_resource_loader(), which refuses external entities with a fatal error instead of loading them
// (no XXE) or silently dropping them. libxml2 before 2.14 has no per-parser resource loader, so entity references
// are not expanded there.
#if LIBXML_VERSION >= 21400
#define QORE_XML_ENTITY_OPTIONS | XML_PARSE_NOENT
//! Refuses external general and parameter entities; loads other resources as libxml2 does by default
/** @param data the parser context (libxml2 passes it when the loader is set without user data)
*/
DLLLOCAL xmlParserErrors qore_xml_document_resource_loader(void* data, const char* url, const char* public_id,
        xmlResourceType type, xmlParserInputFlags flags, xmlParserInput** out);
#else
#define QORE_XML_ENTITY_OPTIONS
#endif

#ifdef DEBUG
#define QORE_XML_PARSER_OPTIONS XML_PARSE_NOBLANKS QORE_XML_PARSER_OPTIONS_ADDONS QORE_XML_ENTITY_OPTIONS
#else
#define QORE_XML_PARSER_OPTIONS XML_PARSE_NOERROR | XML_PARSE_NOWARNING | XML_PARSE_NOBLANKS QORE_XML_PARSER_OPTIONS_ADDONS \
    QORE_XML_ENTITY_OPTIONS
#endif

// Readers report parse errors through QoreXmlReader's per-reader callback.
// NOERROR suppresses that callback too, so release builds must not inherit it
// from the DOM parser defaults: libxml2 can continue after a namespace error.
#define QORE_XML_READER_OPTIONS ((QORE_XML_PARSER_OPTIONS) & ~XML_PARSE_NOERROR)

// HTML parser options for lenient real-world HTML parsing.
//
// HTML_PARSE_RECOVER: keep parsing on errors (essential for malformed HTML5)
// HTML_PARSE_NOERROR / NOWARNING: silence libxml2's stderr noise (the
// caller wants the DOM, not parser diagnostics)
// HTML_PARSE_NOBLANKS: drop ignorable whitespace text nodes
// HTML_PARSE_NONET: never fetch external entities (security — prevents
// SSRF via DTD/external resource loading during parsing)
// HTML_PARSE_IGNORE_ENC: ignore the encoding that a <meta> element names: the
// text is in the encoding of the string that it is given in (qore#8740)
#define QORE_HTML_PARSER_OPTIONS \
    (HTML_PARSE_RECOVER | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING \
     | HTML_PARSE_NOBLANKS | HTML_PARSE_NONET | HTML_PARSE_IGNORE_ENC)

DLLLOCAL QoreStringNode *doString(xmlChar *str);
class QoreXmlNodeData;
class QoreXmlDocData;
DLLLOCAL QoreXmlNodeData *doNode(xmlNodePtr p, QoreXmlDocData *doc);

// Tag types for QoreXmlDoc constructor overloads.  Used so the HTML parsing
// path can be selected at the type level rather than via a runtime bool flag.
struct QoreXmlDocHtmlTag {};
constexpr QoreXmlDocHtmlTag QoreXmlDocHtml{};

//! a string converted to UTF-8, which libxml2 reads text and names in
/** a string in the generic "UTF-16" encoding is converted in the byte order of its byte order mark (big-endian
    without one), after the byte order mark, since Qore's conversion of the generic "UTF-16" encoding reads it as
    big-endian whatever the byte order mark says (qore#8686); a string in any other encoding is converted by Qore

    raises an exception and holds no string if the string cannot be converted
*/
class QoreXmlUtf8String {
public:
   DLLLOCAL QoreXmlUtf8String(const QoreString& str, ExceptionSink* xsink) {
      const QoreString* text = &str;
      if (str.getEncoding() == QCS_UTF16) {
         const char* buf = str.getBuffer();
         size_t size = str.size();
         const QoreEncoding* order = QCS_UTF16BE;
         if (size >= 2) {
            unsigned char b0 = static_cast<unsigned char>(buf[0]);
            unsigned char b1 = static_cast<unsigned char>(buf[1]);
            if (b0 == 0xfe && b1 == 0xff) {
               buf += 2;
               size -= 2;
            } else if (b0 == 0xff && b1 == 0xfe) {
               order = QCS_UTF16LE;
               buf += 2;
               size -= 2;
            }
         }
         explicit_order.reset(new QoreString(buf, size, order));
         text = explicit_order.get();
      }
      utf8.set(text, QCS_UTF8, xsink);
   }

   //! returns an owned reference for a reader that retains the text beyond the constructor
   DLLLOCAL static QoreStringNode* toUtf8Node(const QoreStringNode& str, ExceptionSink* xsink) {
      if (str.getEncoding() == QCS_UTF8) {
         return str.stringRefSelf();
      }
      QoreXmlUtf8String text(str, xsink);
      if (!text) {
         return nullptr;
      }
      // Only a converted temporary can transfer its buffer. Preserve embedded NULs and the full byte count.
      assert(text.utf8.is_temp());
      size_t size = text->size();
      size_t allocated = text->capacity();
      return new QoreStringNode(text.utf8.giveBuffer(), size, allocated, QCS_UTF8);
   }

   //! returns false if the string could not be converted (an exception was raised)
   DLLLOCAL operator bool() const {
      return static_cast<bool>(utf8);
   }

   //! returns the string in UTF-8
   DLLLOCAL const QoreString* operator->() {
      return *utf8;
   }

   //! returns the string in UTF-8
   DLLLOCAL const QoreString* operator*() {
      return *utf8;
   }

private:
   // the text of a generic "UTF-16" string in an explicit byte order; declared before utf8, which may refer to it
   std::unique_ptr<QoreString> explicit_order;
   TempEncodingHelper utf8;
};

class QoreXmlDoc {
private:
   DLLLOCAL void init(const char *buf, int size, const char *encoding = 0) {
#if LIBXML_VERSION >= 21400
      // a context of our own carries the resource loader that refuses external entities
      ptr = nullptr;
      std::unique_ptr<xmlParserCtxt, void (*)(xmlParserCtxt*)> ctxt(xmlNewParserCtxt(), xmlFreeParserCtxt);
      if (!ctxt) {
         return;
      }
      xmlCtxtSetResourceLoader(ctxt.get(), qore_xml_document_resource_loader, nullptr);
      ptr = xmlCtxtReadMemory(ctxt.get(), buf, size, 0, encoding, QORE_XML_PARSER_OPTIONS);
#else
      ptr = xmlReadMemory(buf, size, 0, encoding, QORE_XML_PARSER_OPTIONS);
#endif
   }

   // Lenient HTML parser path (libxml2 htmlReadMemory).  Tolerates
   // real-world malformed HTML5; suitable for crawler / scraper use cases
   // where the input may not be valid XHTML.
   DLLLOCAL void initHtml(const char *buf, int size, const char *encoding = 0) {
      ptr = htmlReadMemory(buf, size, 0, encoding, QORE_HTML_PARSER_OPTIONS);
   }

   // parses XML text in the encoding of the string
   /* libxml2 is given the encoding of the text as Qore reads it, which overrides the one that the XML declaration
      names (qore#8672):
      - text in an ASCII-compatible encoding is parsed in its encoding
      - text in an encoding that is not ASCII-compatible (ex: UTF-16, UTF-32, glibc's "UNICODE", EBCDIC) is
        converted to UTF-8 by Qore and parsed as UTF-8, as XmlReader parses it: libxml2 reads "UTF-16" as
        little-endian, while Qore reads it as big-endian, cannot read "UTF-32" without a byte order mark, and cannot
        read "UNICODE" at all; the document is then in UTF-8, which toString() requires
      - text in the generic "UTF-16" encoding is converted in the byte order of its byte order mark (big-endian
        without one), after the byte order mark, since Qore's conversion of the generic "UTF-16" encoding ignores a
        byte order mark (qore#8686)

      raises an exception and leaves no document if the text cannot be converted
   */
   DLLLOCAL void init(const QoreString& xml, ExceptionSink* xsink) {
      const QoreEncoding* enc = xml.getEncoding();
      if (enc->isAsciiCompat()) {
         init(xml.getBuffer(), static_cast<int>(xml.size()), enc->getCode());
         return;
      }
      ptr = nullptr;
      QoreXmlUtf8String utf8(xml, xsink);
      if (!utf8) {
         return;
      }
      init(utf8->getBuffer(), static_cast<int>(utf8->size()), QCS_UTF8->getCode());
   }

protected:
   xmlDocPtr ptr;

public:
   DLLLOCAL QoreXmlDoc(const char *buf, int size) {
      init(buf, size);
   }
   //! parses the string; raises an exception and leaves no document if it cannot be converted to UTF-8
   DLLLOCAL QoreXmlDoc(const QoreString &xml, ExceptionSink* xsink) {
      init(xml, xsink);
   }
   //! parses the string; raises an exception and leaves no document if it cannot be converted to UTF-8
   DLLLOCAL QoreXmlDoc(const QoreString *xml, ExceptionSink* xsink) {
      init(*xml, xsink);
   }
   // HTML constructor — tag-dispatched to avoid colliding with the XML overloads
   /* the text is parsed in the encoding of the string, which must be ASCII-compatible (parse_html() gives it in
      UTF-8); a <meta> element that names another encoding is ignored (qore#8740)
   */
   DLLLOCAL QoreXmlDoc(const QoreString& html, QoreXmlDocHtmlTag) {
      assert(html.getEncoding()->isAsciiCompat());
      initHtml(html.getBuffer(), html.strlen(), html.getEncoding()->getCode());
   }
   DLLLOCAL QoreXmlDoc(const QoreXmlDoc &orig) {
      ptr = orig.ptr ? xmlCopyDoc(orig.ptr, 1) : 0;
   }
   DLLLOCAL ~QoreXmlDoc() {
      if (ptr) {
         xmlFreeDoc(ptr);
      }
   }
   DLLLOCAL bool isValid() const {
      return ptr;
   }
   DLLLOCAL const char *getVersion() const {
      return ptr ? (const char *)ptr->version : 0;
   }
   DLLLOCAL xmlDocPtr getDocPtr() const {
      return ptr;
   }
   //! returns the encoding that toString() writes the document in
   /** the document's encoding, which is the encoding of the text that it was parsed from (libxml2 is given the
       encoding of the string, which overrides the XML declaration; text in an encoding that is not ASCII-compatible is
       parsed as UTF-8), or UTF-8 if the document has none or its encoding is not ASCII-compatible (qore#8683)
   */
   DLLLOCAL const QoreEncoding* getOutputEncoding() const {
      if (!ptr->encoding) {
         return QCS_UTF8;
      }
      const QoreEncoding* enc = QEM.findCreate(reinterpret_cast<const char*>(ptr->encoding));
      return enc->isAsciiCompat() ? enc : QCS_UTF8;
   }

   //! returns the document as a string in the encoding of the document, with an XML declaration that names it
   /** libxml2 writes the document and its XML declaration in the encoding that it is given, so the string is labeled
       with the encoding of its bytes (qore#8683: the text was labeled as UTF-8 in any encoding)
   */
   DLLLOCAL QoreStringNode *toString(ExceptionSink *xsink) {
      const QoreEncoding* enc = getOutputEncoding();
      xmlChar *x = nullptr;
      int len = 0;
      xmlDocDumpMemoryEnc(ptr, &x, &len, enc->getCode());
      if (!x) {
         xsink->raiseException("XML-DOC-TOSTRING-ERROR", "an error occured converting the XmlDoc object to an XML string");
         return 0;
      }
      std::unique_ptr<xmlChar, void (*)(void*)> holder(x, xmlFree);
      return new QoreStringNode(reinterpret_cast<const char*>(x), static_cast<size_t>(len), enc);
   }

   DLLLOCAL int validateRelaxNG(const char *rng, int size, ExceptionSink *xsink);
   DLLLOCAL int validateSchema(const QoreString& xsd, ExceptionSink *xsink);
   DLLLOCAL int validateSchemaFile(const char* path, ExceptionSink* xsink);
   DLLLOCAL int validateDtd(const QoreString& dtd, ExceptionSink* xsink);
};

#endif
