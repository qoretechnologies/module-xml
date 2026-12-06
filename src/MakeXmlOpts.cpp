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

MakeXmlOpts MakeXmlOpts::createFromHash(const QoreHashNode *hash) {
    MakeXmlOpts opts;

    if (!hash)
        return opts;

    // docVersion
    parseValue(opts.m_docVersion , hash, "docVersion", NT_STRING);
    // encoding
    QoreStringNode *encoding = nullptr;
    parseValue(encoding, hash, "encoding", NT_STRING);
    if (encoding) {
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
        opts.m_encoding = QEM.findCreate(encoding);
    }
    // formatWithWhitespaces
    parseValue(opts.m_formatWithWhitespaces, hash, "formatWithWhitespaces", NT_BOOLEAN);
    // useNumericRefs
    parseValue(opts.m_useNumericRefs, hash, "useNumericRefs", NT_BOOLEAN);
    // dateFormat
    parseValue(opts.m_dateFormat , hash, "dateFormat", NT_STRING);

    return opts;
}


template <>
void MakeXmlOpts::parseValue<std::string>(
        std::string &output, const QoreHashNode *hash,
        const std::string &key, qore_type_t valueType,
        bool mandatory) {
    QoreStringNode *value = nullptr;
    parseValue(value, hash, key, valueType);
    if (value)
        output = value->c_str();
}
