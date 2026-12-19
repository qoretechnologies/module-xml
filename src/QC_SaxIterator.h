/* -*- mode: c++; indent-tabs-mode: nil -*- */
/*
    QC_SaxIterator.h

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

#ifndef _QORE_QC_SAXITERATOR_H

#define _QORE_QC_SAXITERATOR_H

#include "QC_XmlReader.h"
#include "qore/InputStream.h"

#include <string>

DLLEXPORT extern qore_classid_t CID_SAXITERATOR;
DLLLOCAL QoreClass* initSaxIteratorClass(QoreNamespace& ns);

DLLEXPORT extern qore_classid_t CID_FILESAXITERATOR;
DLLLOCAL QoreClass* initFileSaxIteratorClass(QoreNamespace& ns);

DLLEXPORT extern qore_classid_t CID_INPUTSTREAMSAXITERATOR;
DLLLOCAL QoreClass* initInputStreamSaxIteratorClass(QoreNamespace& ns);

DLLLOCAL extern QoreClass* QC_SAXITERATOR;

class QoreSaxIterator : public QoreXmlReaderData, public QoreAbstractIteratorBase {
protected:
    std::string element_name;
    int element_depth = -1;
    int xml_parse_options;
    bool val = false;
    bool exhausted = false;

public:
    DLLLOCAL QoreSaxIterator(InputStream *is, const char* ename, const char* enc, const QoreHashNode* opts, ExceptionSink* xsink) : QoreXmlReaderData(is, enc, setOptions(opts), opts, xsink), element_name(ename) {
    }

    DLLLOCAL QoreSaxIterator(QoreStringNode* xml, const char* ename, const QoreHashNode* opts, ExceptionSink* xsink) : QoreXmlReaderData(xml, setOptions(opts), opts, xsink), element_name(ename) {
    }

    DLLLOCAL QoreSaxIterator(QoreXmlDocData* doc, const char* ename, ExceptionSink* xsink) : QoreXmlReaderData(doc, xsink), element_name(ename), xml_parse_options(QORE_XML_READER_OPTIONS) {
    }

    DLLLOCAL QoreSaxIterator(ExceptionSink* xsink, const char* fn, const char* ename, const char* enc = nullptr, const QoreHashNode* opts = nullptr) : QoreXmlReaderData(fn, enc, setOptions(opts), opts, xsink), element_name(ename) {
    }

    DLLLOCAL QoreSaxIterator(const QoreSaxIterator& old, ExceptionSink* xsink) : QoreXmlReaderData(old, xsink), element_name(old.element_name), xml_parse_options(old.xml_parse_options) {
    }

    DLLLOCAL QoreValue getReferencedValue(ExceptionSink* xsink) {
        if (!val) {
            xsink->raiseException("INVALID-ITERATOR", "the SAX iterator is not positioned on an element");
            return QoreValue();
        }
        SimpleRefHolder<QoreStringNode> holder(getOuterXml(xsink));
        if (!holder || *xsink)
            return QoreValue();
        TempEncodingHelper str(*holder, QCS_UTF8, xsink);
        if (*xsink)
            return QoreValue();
        str.makeTemp();

        QoreXmlReader reader(*str, xml_parse_options, xsink);
        if (!reader)
            return QoreValue();

        ReferenceHolder<QoreHashNode> h(reader.parseXmlData(QCS_UTF8, xml_parse_options, xsink), xsink);
        if (*xsink)
            return QoreValue();
        // issue #2487 element may be present with a prefix
        assert(h->size() == 1);
        return h->getKeyValue(h->getFirstKey()).refSelf();
    }

    DLLLOCAL void reset(ExceptionSink* xsink) {
        // A stream cannot rewind. Leave its current position intact on the unsupported operation.
        if (!inputStream) {
            val = false;
            element_depth = -1;
            exhausted = false;
        }
        QoreXmlReaderData::reset(xsink);
    }

    DLLLOCAL bool next(ExceptionSink* xsink) {
        // Restart replayable sources only after exhaustion, never on a fresh or explicitly reset reader.
        if (exhausted || !reader) {
            if (inputStream) {
                return false;
            }
            reset(xsink);
            if (*xsink) {
                return false;
            }
        }

        while (true) {
            if (readSkipWhitespace(xsink) != 1) {
                val = false;
                exhausted = true;
                break;
            }
            if (nodeType() == XML_READER_TYPE_ELEMENT) {
                if (element_depth >= 0 && element_depth != depth())
                continue;
                const char* n = localName();
                if (n && element_name == n) {
                    if (element_depth == -1)
                        element_depth = depth();

                    if (!val)
                        val = true;
                    break;
                }
            }
        }

        return val;
    }

    DLLLOCAL bool valid() const {
        return val;
    }

    DLLLOCAL virtual const char* getName() const { return "SaxIterator"; }

    DLLLOCAL virtual const QoreTypeInfo* getElementType() const {
        return autoTypeInfo;
    }

    DLLLOCAL int setOptions(const QoreHashNode* opts) {
        return xml_parse_options = getOptions(opts);
    }
};

#endif
