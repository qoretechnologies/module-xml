#!/usr/bin/env qore
# -*- mode: qore; indent-tabs-mode: nil -*-
# compiled by xml-short-string.qtest with qcc: native code holds the short strings of these constants (up to 6 bytes)
# in the values themselves, with no string node behind them (qore#8657)

%modern
%requires xml

const Attribute = {"a": {"^attributes^": {"xmlns:DAV": "DAV:"}, "^value^": "x"}};
const Space = {"a": {"^attributes^": {"xml:space": "keep"}, "^value^": " x "}};
const Cdata = {"a": {"^cdata^": "abc"}};
const Comment = {"a": {"^comment^": "c", "b": 1}};
const Fragment = {"a": {"^xml^": "<b/>"}};
const Xsd = "<x/>";
const XsdFloat = "1.5";
const DateOpts = {"dateFormat": "YYYY", "docVersion": "1.1"};
const EncodingOpts = {"encoding": "latin1"};
# longer than a short string: held in a string node
const LongDateOpts = {"dateFormat": "YYYY-MM-DD", "docVersion": "1.10000"};
const LongEncodingOpts = {"encoding": "ISO-8859-1"};
# not an XML version number (qore#8658)
const BadVersionOpts = {"docVersion": "2.0"};
const BadComment = {"a": {"^comment^": "a--b"}};

string sub bad_comment() {
    try {
        return make_xml(BadComment);
    } catch (hash<ExceptionInfo> ex) {
        return ex.err + ": " + ex.desc;
    }
}

string sub bad_version() {
    try {
        return make_xml({"a": 1}, BadVersionOpts);
    } catch (hash<ExceptionInfo> ex) {
        return ex.err;
    }
}

string sub xsd() {
    try {
        XmlReader reader(new StringInputStream("<a/>"), {"xsd": Xsd});
        return "no exception";
    } catch (hash<ExceptionInfo> ex) {
        return ex.err;
    }
}

# each case is run by its name, so that a crash in one does not hide the others
hash<string, code> Cases = {
    "attribute": string sub () { return make_xml(Attribute); },
    "xml:space": string sub () { return make_xml(Space); },
    "cdata": string sub () { return make_xml(Cdata); },
    "comment": string sub () { return make_xml(Comment); },
    "fragment": string sub () { return make_xml(Fragment); },
    "xsd float": string sub () { return sprintf("%y", convert_xsd_float(XsdFloat)); },
    "xsd": \xsd(),
    "options": string sub () { return make_xml({"a": 2026-12-06T10:20:30}, DateOpts); },
    "encoding": string sub () { string xml = make_xml({"a": "x"}, EncodingOpts); return xml.encoding() + ": " + xml; },
    "comment refusal": \bad_comment(),
    "long options": string sub () { return make_xml({"a": 2026-12-06T10:20:30}, LongDateOpts); },
    "long encoding": string sub () {
        string xml = make_xml({"a": "x"}, LongEncodingOpts);
        return xml.encoding() + ": " + xml;
    },
    "docVersion refusal": \bad_version(),
};

foreach string name in (ARGV ? ARGV : keys Cases) {
    printf("%s: %s\n", name, replace(Cases{name}(), "\n", " "));
}
