/* -*- mode: c++; indent-tabs-mode: nil -*- */
/*
 MakeXmlOpts.cpp

 Qore Programming Language

 Copyright (C) 2022 - 2026 Qore Technologies, s.r.o.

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

#include "MakeXmlOpts.h"

#include <cstdio>

MakeXmlOpts::MakeXmlOpts() :
    // if you're changing default values, update xmlgenerationopts in docs/xml-serialization.doxygen.tmpl!
    m_docVersion("1.0"),
    m_encoding(QCS_UTF8),
    m_formatWithWhitespaces(false),
    m_useNumericRefs(false),
    m_dateFormat("YYYYMMDDHHmmSS")
{}


MakeXmlOpts MakeXmlOpts::createFromFlags(int flags, const QoreEncoding* ccs) {
    MakeXmlOpts opts;
    opts.m_encoding = ccs ? ccs : opts.m_encoding;
    opts.m_formatWithWhitespaces = XGF_ADD_FORMATTING & flags;
    opts.m_useNumericRefs = XGF_USE_NUMERIC_REFS & flags;
    return opts;
}


bool MakeXmlOpts::isXmlEncName(const char* name, size_t len) {
    if (!len || !((name[0] >= 'A' && name[0] <= 'Z') || (name[0] >= 'a' && name[0] <= 'z'))) {
        return false;
    }
    for (size_t i = 1; i < len; ++i) {
        char c = name[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_'
            || c == '-')) {
            return false;
        }
    }
    return true;
}

// Returns true if @p version is an XML version number: XML 1.0 (Fifth Edition) production [26]
// VersionNum ::= '1.' [0-9]+, which includes "1.1" (XML 1.1 allows only that value); the value is written into the
// XML declaration as it is
static bool is_xml_version_num(const std::string& version) {
    if (version.size() < 3 || version[0] != '1' || version[1] != '.') {
        return false;
    }
    for (size_t i = 2; i < version.size(); ++i) {
        if (version[i] < '0' || version[i] > '9') {
            return false;
        }
    }
    return true;
}

MakeXmlOpts MakeXmlOpts::createFromHash(const QoreHashNode *hash) {
    MakeXmlOpts opts;

    if (!hash)
        return opts;

    // docVersion
    parseValue(opts.m_docVersion , hash, "docVersion", NT_STRING);
    if (!is_xml_version_num(opts.m_docVersion)) {
        throw InvalidHash("docVersion");
    }
    // encoding
    QoreValue encoding_value = getValue(hash, "encoding", NT_STRING);
    if (!encoding_value.isNothing()) {
        // a short string has no node (qore#8657)
        QoreStringValueHelper encoding(encoding_value);
        // the name is written into the XML declaration; refuse anything outside the XML EncName production, such as
        // an iconv "//" suffix, before an encoding is created for it
        if (!isXmlEncName(encoding->c_str(), encoding->size())) {
            // the name is quoted with its control characters (an embedded NUL included) as \xHH escapes, so the
            // message shows all of it
            std::string reason("encoding name '");
            for (size_t i = 0; i < encoding->size(); ++i) {
                unsigned char c = static_cast<unsigned char>(encoding->c_str()[i]);
                if (c < 0x20 || c == 0x7f) {
                    char buf[5];
                    snprintf(buf, sizeof(buf), "\\x%02x", c);
                    reason += buf;
                } else {
                    reason += static_cast<char>(c);
                }
            }
            reason += "' cannot be written into an XML declaration; an encoding name must match the XML EncName "
                "production: a letter followed by letters, digits, '.', '_' or '-'";
            throw InvalidHash("encoding", reason);
        }
        opts.m_encoding = QEM.findCreate(*encoding);
    }
    // formatWithWhitespaces
    parseValue(opts.m_formatWithWhitespaces, hash, "formatWithWhitespaces", NT_BOOLEAN);
    // useNumericRefs
    parseValue(opts.m_useNumericRefs, hash, "useNumericRefs", NT_BOOLEAN);
    // dateFormat: dates are formatted into UTF-8 text, so the format is kept in UTF-8
    QoreValue date_format = getValue(hash, "dateFormat", NT_STRING);
    if (!date_format.isNothing()) {
        // a short string has no node (qore#8657)
        ExceptionSink xsink;
        QoreStringValueHelper utf8(date_format, QCS_UTF8, &xsink);
        if (xsink) {
            // the conversion error is replaced by the option error
            xsink.clear();
            throw InvalidHash("dateFormat");
        }
        opts.m_dateFormat.assign(utf8->c_str(), utf8->size());
    }

    return opts;
}


template <>
void MakeXmlOpts::parseValue<std::string>(
        std::string &output, const QoreHashNode *hash,
        const std::string &key, qore_type_t valueType,
        bool mandatory) {
    QoreValue value = getValue(hash, key, valueType, mandatory);
    if (!value.isNothing()) {
        // a short string has no node (qore#8657)
        QoreStringValueHelper str(value);
        // keep the whole value, so that one with an embedded NUL character is not shortened
        output.assign(str->c_str(), str->size());
    }
}


QoreValue MakeXmlOpts::getValue(
        const QoreHashNode *hash, const std::string &key,
        qore_type_t valueType, bool mandatory) {
    assert(hash);
    bool exists = false;
    QoreValue value = hash->getKeyValueExistence(key.c_str(), exists);
    if (!exists) {
        if (mandatory)
            throw InvalidHash(key);
        return QoreValue();
    }
    if (value.getType() != valueType)
        throw InvalidHash(key);
    return value;
}
