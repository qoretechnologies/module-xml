# -*- mode: qore; indent-tabs-mode: nil -*-
# WSDL file locations expand the host's environment variables only for a caller that may read them
# Copyright (C) 2026 Qore Technologies, s.r.o.

/** A bare or legacy WSDL file location expands \c $NAME with the environment variable \c NAME.  The module reads the
    environment of the process it was loaded in, so it expands a variable only for a caller that may read the
    environment itself; for any other caller each variable expands to an empty string, as in the caller's own
    environment (as Util::get_file_from_url() does; qore#6844).  The variable used is \c HOME, which every test
    environment sets and which is not secret.
*/
class WsdlEnvironmentSubstitutionTest inherits QUnit::Test {
    public {
        # the calls of the module that expand a location; a restricted caller may read files, so a failed read's
        # message is checked too
        const Code = "string sub normalize() { return WSDLLib::normalizeLocation('$HOME/x.wsdl'); }\n"
            "*string sub document() { return WSDLLib::getUriDocumentLocation('$HOME/x.wsdl'); }\n"
            # a location given as parts
            "string sub fetch() { try { WSDLLib::getFileFromURL('http://unused.invalid/x.wsdl', {'protocol': 'file', "
            "'path': '/wsdl-env-test-$HOME/x.wsdl'}); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n"
            "string sub fetch_bare() { try { WSDLLib::getFileFromURL('/wsdl-env-test-$HOME/x.wsdl'); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n";

        # the public paths that take a WSDL location: WSDLLib::getWSDL(), WSDLLib::getWebServiceFromUrl() and the
        # SoapClient constructor (wsdl_file and wsdl; SoapClient re-exports and uses WSDL)
        const ApiCode = "string sub get_wsdl() { try { WSDLLib::getWSDL('/wsdl-env-test-$HOME-end.wsdl'); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n"
            "string sub web_service() { try { WSDLLib::getWebServiceFromUrl('/wsdl-env-test-$HOME-end.wsdl'); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n"
            "string sub soap_wsdl_file() { try { new SoapClient({'wsdl_file': '/wsdl-env-test-$HOME-end.wsdl'}); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n"
            "string sub soap_wsdl() { try { new SoapClient({'wsdl': '/wsdl-env-test-$HOME-end.wsdl'}); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n";

        const ApiCalls = ("get_wsdl", "web_service", "soap_wsdl_file", "soap_wsdl");

        const Calls = ("normalize", "document", "fetch", "fetch_bare");
        # a variable that is not set expands to an empty string, as in substitute_env_vars() (qore#9160)
        const UnsetCode = "string sub normalize_unset() { return WSDLLib::normalizeLocation('$QORE_TEST_9160_UNSET/x.wsdl'); }\n"
            "*string sub document_unset() { return WSDLLib::getUriDocumentLocation('$QORE_TEST_9160_UNSET/x.wsdl'); }\n"
            "string sub fetch_unset() { try { WSDLLib::getFileFromURL('http://unused.invalid/x.wsdl', {'protocol': "
            "'file', 'path': '/wsdl-env-test-$QORE_TEST_9160_UNSET/x.wsdl'}); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n"
            "string sub fetch_bare_unset() { try { "
            "WSDLLib::getFileFromURL('/wsdl-env-test-$QORE_TEST_9160_UNSET/x.wsdl'); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n";

        # loads a document in both ways; the result is "loaded" or the error
        const LoadCode = "string sub load_sync(string source, *hash<auto> opts) { try { if (source =~ /^</) { "
            "new WebService(source, opts); } else { WSDLLib::getWebServiceFromUrl(source); } } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'loaded'; }\n"
            "string sub load_async(string source) { try { WsdlPollOperation op(source); while (!op.goalReached()) { "
            "*hash<SocketPollInfo> info = op.continuePoll(); if (!info) { break; } Socket::poll((info,), 30s); } "
            "return op.getOutput() instanceof WebService ? 'loaded' : 'no result'; } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } }\n"
            "string sub load_saved(string source, hash<auto> opts) { try { WebService ws(source, opts); "
            "WebService saved = Serializable::deserialize(ws.serialize()); return saved.getWSDLHash() == "
            "ws.getWSDLHash() ? 'loaded' : 'changed'; } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } }\n"
            "*string sub shown(string text, hash<auto> opts) { return (new WebService(text, opts)).def_path; }\n";

        # the handler of a scheme that this program registers; it reads the location as written
        const HandlerCode = "%requires FileLocationHandler\n"
            "class TestHandler inherits AbstractFileLocationHandler {\n"
            "    private string getTextFileImpl(string scheme, string location, *hash<auto> opts) {\n"
            "        return ReadOnlyFile::readTextFile(getenv('QORE_TEST_WSDL_DIR') + '/' + location);\n    }\n"
            "    private binary getBinaryFileImpl(string scheme, string location, *hash<auto> opts) {\n"
            "        return binary(getTextFileImpl(scheme, location, opts));\n    }\n"
            "    private Qore::AbstractPollOperation getIoPollerForLocationImpl(string scheme, string location, "
            "*hash<auto> opts) {\n        return new ImmediateDataPollOperation("
            "getTextFileImpl(scheme, location, opts));\n    }\n" + (foldl $1 + $2, (map sprintf(
                "    private %s(string scheme, string location, %s*hash<auto> opts) "
                "{\n        throw 'UNIMPLEMENTED';\n    }\n", $1.key, $1.value), {
                "Qore::StreamReader getStreamReaderImpl": "",
                "Qore::InputStream getBinaryStreamImpl": "",
                "writeFileImpl": "data contents, ",
                "OutputStreamWrapper getOutputStreamImpl": "",
            }.pairIterator())) + (foldl $1 + $2, (map sprintf("    private hash<string, hash<FileHandlerOptionInfo>> "
                "get%sOptionsImpl() {\n        return {};\n    }\n", $1), ("Read", "Write"))) + "}\n"
            "FileLocationHandler::registerHandler('x-test', new TestHandler());\n";

        # a file URI is a location of its own: it is never expanded
        const UriCode = "string sub fetch_uri() { try { WSDLLib::getFileFromURL('file:///wsdl-env-test-$HOME/x.wsdl'); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'read'; }\n";
    }

    private {
        string home;

        #! directory of the documents; it has a directory "$HOME" and the directory that $HOME expands to
        TmpDir tmp;

        #! the part of the test that runs
        int part;
    }

    #! runs the cases of the given part
    constructor(int part) : QUnit::Test("WsdlEnvironmentSubstitution-" + part, "1.0") {
        self.part = part;
        addPartCase(1, "trusted code expands the host's environment variables", \trustedTest());
        addPartCase(2, "code restricted from external information gets no variable of the host", \restrictedTest());
        addPartCase(3, "trusted code expands the variables through getWSDL() and SoapClient", \trustedApiTest());
        addPartCase(1, "restricted code gets no variable through getWSDL() and SoapClient", \restrictedApiTest());
        addPartCase(2, "a variable that is not set expands to an empty string", \unsetTest());
        addPartCase(3, "a reference in a document is used as written", \documentReferenceTest());
        addPartCase(1, "a reference in a document from a server is used as written", \servedDocumentTest());
        addPartCase(2, "a reference is used as written in a call that a sandbox governs", \governedCallTest());
        addPartCase(3, "a policy reference to another document is used as written", \policyReferenceTest());
        addPartCase(1, "a reference that another location handler would expand is refused", \handlerReferenceTest());
        addPartCase(2, "a caller restricted from the file system reads no file", \noFileSystemTest());
        addPartCase(3, "a location that the caller gives is expanded once", \callerLocationTest());
        addPartCase(1, "a document is decoded with its own encoding", \encodingTest());
        addPartCase(2, "a saved object keeps the directory that the caller gave", \savedObjectTest());
        addPartCase(3, "a text with characters before the document is not a location", \documentTextTest());
        addPartCase(1, "a document with an invalid byte is not a location", \invalidByteTest());
        addPartCase(2, "a damaged document is not a location", \damagedDocumentTest());
        addPartCase(3, "a directory of the caller with a connection is expanded", \connectionDirectoryTest());
        addPartCase(1, "the location of the document is kept as given", \documentLocationMemberTest());
        addPartCase(2, "a document that code with a lent object added is restored", \lentDocumentRestoreTest());
        addPartCase(3, "a saved object keeps the location of its document", \savedLocationTest());
        addPartCase(3, "a web service saved by an old version", \oldServiceTest());
        addPartCase(1, "a reference back to the document with a variable in its location", \rootReferenceTest());
        addPartCase(2, "locations that their handler uses as written", \otherHandlerTest());
        addPartCase(1, "forms of a reference below the location of the caller", \referenceFormTest());
        addPartCase(1, "references are resolved against a location with variables", \resolutionTest());
        addPartCase(2, "a location that is set after the object was created", \changedLocationTest());
        addPartCase(3, "restricted code restores an object of an older version", \restrictedRestoreTest());
        set_return_value(main());
    }

    #! adds a case of the given part
    private addPartCase(int case_part, string name, code test) {
        if (part == case_part) {
            addTestCase(name, test);
        }
    }

    globalSetUp() {
        home = ENV.HOME ?? "";
        if (home.size() < 2) {
            throw "TEST-ENVIRONMENT-ERROR", "this test needs the environment variable HOME";
        }
        tmp = new TmpDir();
        # the literal directory has the schemas; the directory of the expanded name has other documents
        writeDocument("$HOME/ref.xsd", schema("urn:y", '<xsd:element name="y" type="xsd:string"/>'));
        writeDocument("$HOME/part.xsd", '<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema">'
            '<xsd:element name="part" type="xsd:string"/></xsd:schema>');
        writeDocument("$HOME/part.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" '
            'targetNamespace="urn:part"><message name="M"/></definitions>');
        writeDocument("nested.xsd", schema("urn:n", '<xsd:import namespace="urn:y" schemaLocation="$HOME/ref.xsd"/>'));
        writeDocument(home + "/own.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        writeDocument(home + "/$HOME-end.xsd", schema("urn:y", '<xsd:element name="y" type="xsd:string"/>'));
        writeDocument(home + "/own.wsdl", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'
            '<xsd:import namespace="urn:y" schemaLocation="$HOME-end.xsd"/>'));
    }

    globalTearDown() {
        delete tmp;
    }

    private writeDocument(string name, string text) {
        string path = tmp.path + DirSep + name;
        Dir d();
        d.chdir(dirname(path));
        if (!d.exists()) {
            d.create(0700);
        }
        File f();
        f.open2(path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
        f.write(text);
    }

    private static string schema(string ns, string content) {
        return '<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema" targetNamespace="' + ns + '">' + content
            + '</xsd:schema>';
    }

    private static string wsdl(string types, string imports = "") {
        return '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" xmlns:tns="urn:x" targetNamespace="urn:x">'
            + imports + '<types>' + schema("urn:x", types) + '</types><message name="M"/><portType name="P">'
            '<operation name="op"><input message="tns:M"/></operation></portType></definitions>';
    }

    #! the document references; key -> document
    private hash<string, string> references() {
        string dir = tmp.path;
        return {
            "import, absolute path": wsdl('<xsd:import namespace="urn:y" schemaLocation="' + dir + '/$HOME/ref.xsd"/>'),
            "import, file URI": wsdl('<xsd:import namespace="urn:y" schemaLocation="file://' + dir
                + '/$HOME/ref.xsd"/>'),
            "import, character reference": wsdl('<xsd:import namespace="urn:y" schemaLocation="' + dir
                + '/&#36;HOME/ref.xsd"/>'),
            "include": wsdl('<xsd:include schemaLocation="' + dir + '/$HOME/part.xsd"/>'),
            "nested schema": wsdl('<xsd:import namespace="urn:n" schemaLocation="' + dir + '/nested.xsd"/>'),
            "WSDL import": wsdl("", '<import namespace="urn:part" location="' + dir + '/$HOME/part.wsdl"/>'),
        };
    }

    #! references relative to the current directory name no file; the error gives the location that was read
    private static hash<string, string> missingReferences() {
        return map {$1: wsdl('<xsd:import namespace="urn:y" schemaLocation="' + $1 + '"/>')},
            ("file://wsdl-env-test/a-$HOME-end.xsd", "FILE://wsdl-env-test/a-$HOME-end.xsd",
            "wsdl-env-test/a-$HOME-end.xsd");
    }

    private Program loader(string label) {
        Program p(PO_NEW_STYLE | (label == "restricted" ? PO_NO_EXTERNAL_INFO : 0));
        p.loadModule("WSDL");
        p.parse(LoadCode, label);
        return p;
    }

    documentReferenceTest() {
        assertTrue(home.size() > 1, "the test environment sets HOME");
        foreach string who in ("trusted", "restricted") {
            Program p = loader(who);
            foreach string call in ("load_sync", "load_async") {
                foreach hash<auto> i in (references().pairIterator()) {
                    assertEq("loaded", p.callFunction(call, i.value), sprintf("%s, %s(): %s", who, call, i.key));
                }
                foreach hash<auto> i in (missingReferences().pairIterator()) {
                    string rv = p.callFunction(call, i.value);
                    assertRegex("^FILE-OPEN2-ERROR: ", rv, sprintf("%s, %s(): %s: no such file", who, call, i.key));
                    assertTrue(rv.find("a-$HOME-end.xsd") >= 0, sprintf("%s, %s(): %s is read as written: %y", who,
                        call, i.key, rv));
                    assertEq(-1, rv.find("a-" + home), sprintf("%s, %s(): %s: no value", who, call, i.key));
                }
            }
        }
    }

    #! trusted code that loads a document for sandboxed code: its own location is expanded, those of the document
    #! are not
    governedCallTest() {
        list<string> forms = ("file://zz/$QORE_TEST_WSDL_NAME/x.xsd", "file://$QORE_TEST_WSDL_NAME",
            "file://./$QORE_TEST_WSDL_NAME", "/zz/$QORE_TEST_WSDL_NAME/x.xsd", "zz/$QORE_TEST_WSDL_NAME/x.xsd",
            "file:///zz/$QORE_TEST_WSDL_NAME/x.xsd", "file:///zz/%24QORE_TEST_WSDL_NAME/x.xsd",
            "/zz/$(QORE_TEST_WSDL_NAME)/x.xsd", "/zz/${QORE_TEST_WSDL_NAME}/x.xsd");
        # served by name; the schemas are imported by a document that names no variable itself
        hash<string, string> docs;
        foreach string form in (forms) {
            docs{"schema-import-" + $#} = wsdl('<xsd:import namespace="urn:y" schemaLocation="' + form + '"/>');
            docs{"schema-include-" + $#} = wsdl('<xsd:include schemaLocation="' + form + '"/>');
            docs{"import-" + $#} = wsdl("", '<import namespace="urn:part" location="' + form + '"/>');
            docs{"nested-" + $#} = wsdl('<xsd:import namespace="urn:n" schemaLocation="@URL@/x' + $# + '.xsd"/>');
            docs{"x" + $# + ".xsd"} = schema("urn:n", '<xsd:import namespace="urn:y" schemaLocation="' + form + '"/>');
        }
        Socket s();
        s.bindINET("127.0.0.1", "0", True);
        s.listen();
        string url = sprintf("http://127.0.0.1:%d", s.getSocketInfo().port);
        docs = map {$1.key: replace($1.value, "@URL@", url)}, docs.pairIterator();
        Counter done(1);
        background sub () {
            on_exit done.dec();
            on_exit s.close();
            while (True) {
                Socket c = s.accept();
                hash<auto> h = c.readHTTPHeader(30s);
                *string text = docs{substr(h.path, 1)};
                c.sendHTTPResponse(text ? 200 : 404, "OK", "1.1", {"Content-Type": "text/xml", "Connection": "close"},
                    text ?? "none");
                c.close();
                if (h.path == "/stop") {
                    return;
                }
            }
        }();
        on_exit {
            HTTPClient hc({"url": url + "/stop"});
            try {
                hc.get("/stop");
            } catch (hash<ExceptionInfo> ex) {
                # the server answers with 404
            }
            done.waitForZero();
        }
        foreach hash<auto> i in (docs.pairIterator()) {
            writeDocument("docs/" + i.key, i.value);
        }
        list<string> names = map $1, keys docs, $1 !~ /xsd$/;
        writeDocument("names", names.join("\n"));
        string out = runChild("%requires json\n" + LoadCode + sprintf("const Url = '%s';\nconst Dir = '%s';\n", url,
            tmp.path) + "Program sub governor(bool files) {\n"
            "    Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO);\n    SandboxManager sm();\n"
            "    sm.setNetworkDefaultPolicy(True);\n    sm.setFilesystemDefaultPolicy(files);\n"
            "    p.setSandboxManager(sm);\n    return p;\n}\n"
            "hash<string, string> r;\n"
            "foreach bool files in ((True, False)) {\n    Program p = governor(files);\n"
            "    foreach string name in (ReadOnlyFile::readTextFile(Dir + '/names').split(\"\\n\")) {\n"
            "        string text = ReadOnlyFile::readTextFile(Dir + '/docs/' + name);\n"
            "        string k = (files ? 'files' : 'no files') + ', ' + name + ': ';\n"
            "        r{k + 'text'} = SandboxManager::callGoverned(auto sub () { return load_sync(text); }, p);\n"
            "        r{k + 'text, polled'} = SandboxManager::callGoverned(auto sub () { return "
            "load_async(text); }, p);\n"
            "        r{k + 'fetched'} = SandboxManager::callGoverned(auto sub () { return load_sync(Url + '/' + "
            "name); }, "
            "p);\n"
            "        r{k + 'fetched, polled'} = SandboxManager::callGoverned(auto sub () { return "
            "load_async(Url + '/' + "
            "name); }, p);\n    }\n"
            "}\n"
            "r.own = SandboxManager::callGoverned(auto sub () { return load_sync('/zz/$QORE_TEST_WSDL_NAME.wsdl'); }, "
            "governor(True));\n"
            "printf('%s', make_json(r));\n", "QORE_TEST_WSDL_NAME=planted-name-value");
        hash<auto> r = parse_json(out);
        # the location of the caller is still expanded
        assertGe(0, (remove r.own).find("/zz/planted-name-value.wsdl"), "the caller's own location");
        assertEq(2 * 4 * names.size(), r.size(), "results");
        foreach hash<auto> i in (r.pairIterator()) {
            assertNeq("loaded", i.value, i.key);
            assertEq(-1, i.value.find("planted"), i.key + ": no value: " + i.value);
        }
        # the errors for a location of a file have the location as the document gives it
        foreach string k in ("text", "text, polled", "fetched", "fetched, polled") {
            foreach string f in ("files", "no files") {
                foreach string n in ("schema-import-0", "schema-import-1", "schema-import-2", "schema-import-5",
                    "nested-0", "import-1") {
                    string key = f + ", " + n + ": " + k;
                    # a document from a server, as the nested one always is, may not name a local file; a path without
                    # a scheme is one on the server
                    if (k =~ /^fetched/ || n == "nested-0") {
                        if (r{key} =~ /^WSDL-LOCATION-ERROR: /) {
                            assertRegex("a reference in a document names a local file, ", r{key}, key);
                            continue;
                        }
                    }
                    assertGe(0, r{key}.find("$QORE_TEST_WSDL_NAME"), key + ": as written: " + r{key});
                }
            }
        }
    }

    policyReferenceTest() {
        string wsp = 'xmlns:wsp="http://www.w3.org/ns/ws-policy" xmlns:wsam="http://www.w3.org/2007/05/addressing/metadata" '
            'xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd"';
        writeDocument("$HOME/policy.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" ' + wsp
            + ' targetNamespace="urn:p"><wsp:Policy wsu:Id="A"><wsam:Addressing><wsp:Policy/></wsam:Addressing>'
            '</wsp:Policy></definitions>');
        string text = '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" ' + wsp + ' xmlns:tns="urn:x" '
            'xmlns:soap="http://schemas.xmlsoap.org/wsdl/soap/" targetNamespace="urn:x">'
            '<import namespace="urn:p" location="$HOME/policy.wsdl"/><message name="M"/><portType name="P">'
            '<operation name="op"><input message="tns:M"/></operation></portType><binding name="B" type="tns:P">'
            '<wsp:PolicyReference URI="$HOME/policy.wsdl#A"/><soap:binding style="document" '
            'transport="http://schemas.xmlsoap.org/soap/http"/><operation name="op"><soap:operation soapAction=""/>'
            '<input><soap:body use="literal"/></input></operation></binding></definitions>';
        writeDocument("policy-user.wsdl", text);
        foreach WebService ws in ((new WebService(text, {"def_path": tmp.path}),
                WSDLLib::getWebServiceFromUrl(tmp.path + "/policy-user.wsdl"))) {
            assertTrue(ws.getAddressingPolicy(ws.getOperation("op"), "B").required, "the policy is found: " + $#);
        }
    }

    handlerReferenceTest() {
        writeConnections();
        string own = schema("urn:own", '<xsd:element name="own" type="xsd:string"/>');
        writeDocument("planted-name/own.xsd", own);
        string root = wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>');
        writeDocument("planted-name/conn.wsdl", root);
        list<string> refs = (
            "conn://fs/$QORE_TEST_WSDL_NAME/own.xsd",
            "conn://fs/${QORE_TEST_WSDL_NAME}/own.xsd",
            "conn://fs/$(QORE_TEST_WSDL_NAME)/own.xsd",
            # another name of the scheme, and schemes that FileLocationHandler takes for a path
            "connection://fs/$QORE_TEST_WSDL_NAME/own.xsd",
            "x-y://zz/$QORE_TEST_WSDL_NAME/own.xsd",
            "file+x://zz/${QORE_TEST_WSDL_NAME}/own.xsd",
            "a.b:///zz/$(QORE_TEST_WSDL_NAME)/own.xsd",
            "rest://127.0.0.1:1/x{swagger=file:///zz/$QORE_TEST_WSDL_NAME/x.json}",
            # the value of an option can be computed
            'rest://127.0.0.1:1/x{swagger={%EVAL="file:///zz/"+chr(36)+"QORE_TEST_WSDL_NAME/x.json"}}',
            'rest://127.0.0.1:1/x{swagger={%EVAL="file:///zz/\x24"+"QORE_TEST_WSDL_NAME/x.json"}}',
            'rest://127.0.0.1:1/x{swagger=$<http://127.0.0.1:1/loc>}',
            'data://none{encoding={%EVAL="UTF"+"-8"}}',
            "conn://fs/other/own.xsd{encoding=UTF-8}",
            "conn://fs/planted-name/own.xsd",
            "rest://127.0.0.1:1/$metadata",
            "rest:zz/$QORE_TEST_WSDL_NAME/own.xsd",
        );
        list<string> docs = map wsdl('<xsd:import namespace="urn:own" schemaLocation="'
            + replace(replace($1, '"', "&quot;"), "<", "&lt;") + '"/>'), refs;
        string code = "%requires json\n" + LoadCode + "hash<string, list<auto>> r;\n";
        foreach string doc in (docs) {
            writeDocument("ref-" + $#, doc);
            code += sprintf("r{'%d'} = (load_sync(ReadOnlyFile::readTextFile('%s/ref-%d')), "
                "load_async(ReadOnlyFile::readTextFile('%s/ref-%d')));\n", $#, tmp.path, $#, tmp.path, $#);
        }
        string caller = "conn://fs/$QORE_TEST_WSDL_NAME/conn.wsdl";
        code += sprintf("r.caller = (load_sync('%s'), load_async('%s'));\nprintf('%%s', make_json(r));\n", caller, caller);
        hash<auto> rows = parse_json(runChild(code, connectionEnvironment()));
        hash<auto> r = map {refs[$#]: rows{string($#)}}, refs;
        assertEq(("loaded", "loaded"), rows.caller, "the caller's own location with a connection is expanded");
        # a document may not name a connection that it was not read through
        foreach string rv in (remove r{"conn://fs/planted-name/own.xsd"}) {
            assertRegex("^WSDL-LOCATION-ERROR: a reference in a document names a connection, ", rv,
                "a reference without a variable");
        }
        foreach string rv in (remove r{"rest://127.0.0.1:1/$metadata"}) {
            assertRegex("^HTTPCLIENT-", rv, "nothing expands the path of this location, so it is used");
        }
        # without "//" this is the name of a file
        foreach string rv in (remove r{"rest:zz/$QORE_TEST_WSDL_NAME/own.xsd"}) {
            assertEq(-1, rv.find("planted"), "as written: " + rv);
            assertGe(0, rv.find("$QORE_TEST_WSDL_NAME"), "as written: " + rv);
        }
        assertEq(13, r.size());
        foreach hash<auto> i in (r.pairIterator()) {
            foreach string rv in (i.value) {
                # a document may not name a connection that it was not read through, whatever its path has
                assertRegex(i.key =~ /^conn/ ? "^WSDL-LOCATION-ERROR: a reference in a document names a connection, "
                    : "^WSDL-LOCATION-ERROR: the reference .* in a document "
                    + (i.key =~ /\}$/ ? "has location options" : "names an environment variable"), rv, i.key);
                assertEq(-1, rv.find("planted"), i.key + ": no value: " + rv);
            }
        }
    }

    noFileSystemTest() {
        Program p(PO_NEW_STYLE | PO_NO_FILESYSTEM);
        p.loadModule("WSDL");
        p.parse(LoadCode, "no-filesystem");
        foreach string call in ("load_sync", "load_async") {
            foreach hash<auto> i in (references().pairIterator()) {
                assertRegex(call == "load_async"
                    ? "^PERMISSION-DENIED: the calling code may not use this \"file\" location, as it is restricted from "
                        "the FILESYSTEM functional domain$"
                    : "^PERMISSION-DENIED: a local file cannot be read: ", p.callFunction(call, i.value),
                    sprintf("%s(): %s", call, i.key));
            }
            assertRegex("^PERMISSION-DENIED: ", p.callFunction(call, tmp.path + "/$HOME/part.wsdl"), call
                + "(): the caller's path");
        }
    }

    servedDocumentTest() {
        hash<string, string> refs = references();
        list<string> names = keys refs;
        Socket s();
        s.bindINET("127.0.0.1", "0", True);
        s.listen();
        int port = s.getSocketInfo().port;
        # the paths of the references that the server was asked for
        hash<string, bool> asked();
        Counter done(1);
        background sub () {
            on_exit done.dec();
            on_exit s.close();
            while (True) {
                Socket c = s.accept();
                hash<auto> h = c.readHTTPHeader(30s);
                *string text;
                if (h.path =~ /^\/[0-9]+\.wsdl$/) {
                    text = refs{names[(h.path =~ x/([0-9]+)/)[0].toInt()]};
                } else if (h.path.startsWith(tmp.path)) {
                    # a path in a served document is a path of the server
                    asked{h.path} = True;
                    text = ReadOnlyFile::readTextFile(h.path);
                }
                c.sendHTTPResponse(200, "OK", "1.1", {"Content-Type": "text/xml", "Connection": "close"},
                    text ?? "none");
                c.close();
                if (h.path == "/stop") {
                    return;
                }
            }
        }();
        on_exit {
            HTTPClient hc({"url": sprintf("http://127.0.0.1:%d/stop", port)});
            hc.get("/stop");
            done.waitForZero();
        }
        foreach string who in ("trusted", "restricted") {
            Program p = loader(who);
            foreach string call in ("load_sync", "load_async") {
                foreach string name in (names) {
                    string rv = p.callFunction(call, sprintf("http://127.0.0.1:%d/%d.wsdl", port, $#));
                    string label = sprintf("%s, %s(): %s", who, call, name);
                    if (name == "import, file URI") {
                        # a document from a server may not name a local file
                        assertRegex("^WSDL-LOCATION-ERROR: a reference in a document names a local file, ", rv, label);
                    } else {
                        assertEq("loaded", rv, label);
                    }
                }
            }
        }
        foreach string name in ("ref.xsd", "part.xsd", "part.wsdl") {
            assertTrue(asked{tmp.path + "/$HOME/" + name} ?? False, name + ": the server got the path as written");
        }
        # a directory that the caller gives as an HTTP location is used as written too, also by a restored object
        string text = wsdl('<xsd:import namespace="urn:y" schemaLocation="ref.xsd"/>');
        hash<auto> opts = {"def_path": sprintf("http://127.0.0.1:%d%s/$HOME", port, tmp.path)};
        foreach string who in ("trusted", "restricted") {
            Program p = loader(who);
            foreach string call in ("load_sync", "load_saved") {
                remove asked{tmp.path + "/$HOME/ref.xsd"};
                assertEq("loaded", p.callFunction(call, text, opts), sprintf("%s, %s(): directory", who, call));
                assertTrue(asked{tmp.path + "/$HOME/ref.xsd"} ?? False, sprintf("%s, %s(): the server got the "
                    "directory as written", who, call));
            }
        }
    }

    callerLocationTest() {
        Program p = loader("trusted");
        # the directory is expanded; the references of the document are relative to it and used as written
        string own = tmp.path + "$HOME/own.wsdl";
        assertEq("loaded", p.callFunction("load_sync", own), "the caller's path");
        assertEq("loaded", p.callFunction("load_async", own), "the caller's path, polled");
        # a file URI is not expanded by the synchronous methods, and neither is the directory that it gives; the polled
        # form expands it
        writeDocument("$HOME/uri.wsdl", wsdl('<xsd:import namespace="urn:y" schemaLocation="ref.xsd"/>'));
        string uri = "file://" + tmp.path + "/$HOME/uri.wsdl";
        assertEq("loaded", p.callFunction("load_sync", uri), "the caller's file URI");
        assertRegex("^FILE-OPEN2-ERROR: .*" + home + "/uri.wsdl", p.callFunction("load_async", uri),
            "the caller's file URI, polled");
        writeDocument(home + "/uri.wsdl", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        foreach string form in ("$HOME", "${HOME}", "$(HOME)", "%24HOME") {
            assertEq("loaded", p.callFunction("load_async", "file://" + tmp.path + "/" + form + "/uri.wsdl"),
                "file URI, polled: " + form);
            if (form !~ /^%/) {
                assertEq("loaded", p.callFunction("load_async", tmp.path + "/" + form + "/uri.wsdl"),
                    "path, polled: " + form);
            }
        }
        # the read options of the polled form are kept for the caller's location
        assertRegex("^PARSE-XML-EXCEPTION: ", p.callFunction("load_async", tmp.path
            + "/$HOME/uri.wsdl{max_file_len=5}"), "the caller's read options: only the start of the file is read");
        # also if there is a "$" in the path that names no variable; in a file URI a name begins with a letter
        string plain = wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>');
        foreach string name in ("a$.wsdl", "$1.wsdl", "$_X.wsdl") {
            writeDocument(home + "/" + name, plain);
            string prefix = "file://" + tmp.path + "/%24HOME/" + name;
            assertEq("loaded", p.callFunction("load_async", prefix), prefix);
            assertEq("loaded", p.callFunction("load_async", prefix + "{max_file_len=100000}"), prefix + ", options");
            assertRegex("^PARSE-XML-EXCEPTION: ", p.callFunction("load_async", prefix + "{max_file_len=5}"), prefix);
            assertRegex("^PARSE-ERROR: ", p.callFunction("load_async", prefix + "{max_file_len=(%25EVAL=1+2)}"),
                prefix + ", an option without a literal value");
            assertRegex("^PARSE-ERROR: ", p.callFunction("load_async", tmp.path + "/$HOME/" + name
                + "{max_file_len=(%EVAL=1+2)}"), name + ", an option of a path without a literal value");
            assertRegex("^LOCATION-ERROR: file location .* unsupported read option.*bad", p.callFunction("load_async",
                prefix + "{bad=1}"), prefix);
            # a single word is named in no error, whether FileLocationHandler or this module reads the options
            foreach string location in ((prefix, tmp.path + "/$HOME/" + name)) {
                foreach string word in ("{badword}", "{\"badword\"}") {
                    string err = p.callFunction("load_async", location + word);
                    assertRegex("^LOCATION-ERROR: file location .* unsupported read option.*<masked>", err,
                        location + word);
                    assertEq(-1, err.find("badword"), location + word + ": the word is not given");
                }
                # the name of an option is one
                assertRegex("^LOCATION-ERROR: ", p.callFunction("load_async", location + "{max_file_len}"),
                    location + ", an option without a value");
            }
        }
        # a value is used as it is, also with a "$" in it
        string dollar = "a$QORE_TEST_WSDL_B";
        writeDocument(dollar + "/own.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        writeDocument(dollar + "/d.wsdl", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        string once = runChild(LoadCode + sprintf("foreach string l in (('%s/$QORE_TEST_WSDL_A/d.wsdl', "
            "'%s/$QORE_TEST_WSDL_AB$QORE_TEST_WSDL_A/d.wsdl')) { printf(\"%%s\\n%%s\\n\", load_sync(l), "
            "load_async(l)); }\n", tmp.path, tmp.path),
            "QORE_TEST_WSDL_A='" + dollar + "' QORE_TEST_WSDL_B=planted");
        assertEq("loaded\nloaded\nloaded\nloaded", once, "a value with a dollar sign");

        string text = wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>');
        hash<auto> opts = {"def_path": tmp.path + "$HOME"};
        assertEq("loaded", p.callFunction("load_sync", text, opts), "the caller's directory");
        assertEq("loaded", p.callFunction("load_sync", wsdl("", '<import namespace="urn:own" location="own.xsd"/>'),
            opts), "the caller's directory for a WSDL import");
        assertEq("loaded", p.callFunction("load_saved", text, opts), "the caller's directory, saved and restored");
        # a path stays a path if the value of its variable looks like a URL; the environment is read at the start of a
        # process
        list<string> lines = runChild("printf(\"%s\\n\", WSDLLib::normalizeLocation('$QORE_TEST_WSDL_URL'));\n"
            "printf(\"%s\\n\", WSDLLib::getUriDocumentLocation('$QORE_TEST_WSDL_URL'));\n",
            "QORE_TEST_WSDL_URL=http://127.0.0.1:1/x.wsdl").split("\n");
        assertEq(2, lines.size(), sprintf("the child's output: %y", lines));
        map assertRegex("^file:///.*x\\.wsdl$", $1, "a file location"), lines;

        string out = runChild("try { new WebService('" + text + "', {'def_path': '$QORE_TEST_WSDL_URL'}); } "
            "catch (hash<ExceptionInfo> ex) { printf(ex.err); }\n", "QORE_TEST_WSDL_URL=http://127.0.0.1:1");
        assertEq("FILE-OPEN2-ERROR", out, "a directory stays a directory");

        # the characters of a value have no meaning
        foreach string name in ("my dir", "p%zz", "h#1", "q?x", "$HOME") {
            string dir = tmp.path + "/" + name;
            writeDocument(name + "/own.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
            foreach string prefix in ("", "file://") {
                out = runChild("new WebService('" + text + "', {'def_path': '" + prefix
                    + "$QORE_TEST_WSDL_DIR'}); printf('loaded');\n", "QORE_TEST_WSDL_DIR='" + dir + "'");
                assertEq("loaded", out, sprintf("directory %y", prefix + name));
            }
        }

        # restricted code gets an empty value
        string rv = loader("restricted").callFunction("load_sync", text, opts);
        assertRegex("^FILE-OPEN2-ERROR: ", rv, "the directory is expanded with an empty value");
        assertEq(-1, rv.find(tmp.path + home), "no variable of the host");

        # the member and the options show the directory as the caller gave it
        assertEq(opts.def_path, p.callFunction("shown", text, opts), "the value is not shown");

        # a legacy file://directory keeps its rules: an absolute reference is relative to the directory
        string cwd = getcwd();
        on_exit chdir(cwd);
        chdir(tmp.path);
        string own_name = home + "/own.xsd";
        foreach string ref in ("own.xsd", own_name) {
            assertEq("loaded", p.callFunction("load_sync", wsdl('<xsd:import namespace="urn:own" schemaLocation="'
                + ref + '"/>'), {"def_path": "file://" + (ref == own_name ? "." : "." + home)}), "legacy: " + ref);
        }
        # with a variable it is used as the path that the variable gives
        foreach string dir in ("file://.$HOME", "file://" + basename(tmp.path) + "$HOME") {
            chdir(dir == "file://.$HOME" ? tmp.path : dirname(tmp.path));
            assertEq("loaded", p.callFunction("load_sync", text, {"def_path": dir}), "legacy, expanded: " + dir);
        }

        # code that the object was lent to does not learn the value from the documents that it adds
        XsdSchema lent((), {"def_path": "/wsdl-env-test$HOME"});
        Program borrower(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO);
        borrower.loadModule("WSDL");
        borrower.parse("string sub add(XsdSchema s, string xsd) { try { s.addSchemaString(xsd); } "
            "catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } return 'loaded'; }\n", "borrower");
        rv = borrower.callFunction("add", lent, schema("urn:z",
            '<xsd:import namespace="urn:own" schemaLocation="none.xsd"/>'));
        assertRegex("^FILE-OPEN2-ERROR: ", rv, "lent object");
        assertEq(-1, rv.find(home), "no value for the code that the object was lent to: " + rv);
        # the owner of the object still gets it, also after that call
        try {
            lent.addSchemaString(schema("urn:w", '<xsd:import namespace="urn:own" schemaLocation="none.xsd"/>'));
            fail("a schema that does not exist is loaded");
        } catch (hash<ExceptionInfo> ex) {
            assertEq("FILE-OPEN2-ERROR", ex.err, "trusted caller");
            assertGe(0, ex.desc.find("/wsdl-env-test" + home), "the value for the owner: " + ex.desc);
        }
    }

    encodingTest() {
        # the bytes of a document are decoded with its own encoding in both ways
        string body = schema("urn:latin", '<xsd:element name="caf' + <c3a9>.toString("UTF-8") + '" type="xsd:string"/>');
        File f();
        f.open2(tmp.path + "/latin.xsd", O_CREAT | O_WRONLY | O_TRUNC, 0600);
        f.write(binary(convert_encoding('<?xml version="1.0" encoding="ISO-8859-1"?>' + body, "ISO-8859-1")));
        f.close();
        string main = wsdl('<xsd:import namespace="urn:latin" schemaLocation="latin.xsd"/>');
        f.open2(tmp.path + "/utf16.wsdl", O_CREAT | O_WRONLY | O_TRUNC, 0600);
        f.write(<fffe> + binary(convert_encoding('<?xml version="1.0" encoding="UTF-16"?>' + main, "UTF-16LE")));
        f.close();
        Program p = loader("trusted");
        foreach string call in ("load_sync", "load_async") {
            assertEq("loaded", p.callFunction(call, tmp.path + "/utf16.wsdl"), call);
        }
    }

    documentTextTest() {
        string document = '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" '
            'xmlns:soap="http://schemas.xmlsoap.org/wsdl/soap/" xmlns:tns="urn:x" targetNamespace="urn:x">'
            '<documentation>$QORE_TEST_WSDL_NAME ${QORE_TEST_WSDL_NAME} $(QORE_TEST_WSDL_NAME)</documentation>'
            '<message name="M"/><portType name="P"><operation name="op"><input message="tns:M"/></operation></portType>'
            '<binding name="B" type="tns:P"><soap:binding style="document" '
            'transport="http://schemas.xmlsoap.org/soap/http"/><operation name="op"><soap:operation soapAction=""/>'
            '<input><soap:body use="literal"/></input></operation></binding><service name="S"><port name="B" '
            'binding="tns:B"><soap:address location="http://127.0.0.1:1/"/></port></service></definitions>';
        string bom = <efbbbf>.toString("UTF-8");
        hash<string, string> before = {
            "nothing": "",
            "newline": "\n",
            "space": " ",
            "tab": "\t",
            "CRLF": "\r\n",
            "mixed": " \r\n\t\n ",
            "byte order mark": bom,
            "byte order mark and newline": bom + "\n",
            "newline and byte order mark": "\n" + bom,
            "bytes of a byte order mark as characters": convert_encoding(<c3afc2bbc2bf>.toString("UTF-8"), "UTF-8"),
            "no-break space": <c2a0>.toString("UTF-8"),
            "zero width space": <e2808b>.toString("UTF-8"),
            "control character": "\x01",
            "much white space": strmul(" \n", 200000),
        };
        writeDocument("texts.json", make_json(map {$1.key: ($1.value + document,
            $1.value + '<?xml version="1.0" encoding="UTF-8"?>' + document)}, before.pairIterator()));
        string code = "%requires json\n%requires SoapClient\n%requires SoapClientIo\n"
            "%requires SoapDataProvider\n" + LoadCode
            + "string sub load(code c) { try { c(); } catch (hash<ExceptionInfo> ex) { return ex.err + ': ' "
            "+ ex.desc; } return 'loaded'; }\n"
            "our hash<string, code> ways = {\n"
            "    'WebService': sub (string t) { new WebService(t); },\n"
            "    'getWSDL()': sub (string t) { *string d; *string l; string g = WSDLLib::getWSDL(t, NOTHING, NOTHING, "
            "\\d, \\l); if (g != t || d || l) { throw 'CHANGED', g; } new WebService(g); },\n"
            "    'getWebServiceFromUrl()': sub (string t) { WSDLLib::getWebServiceFromUrl(t); },\n"
            "    'WsdlPollOperation': sub (string t) { string rv = load_async(t); if (rv != 'loaded') { "
            "throw (rv =~ x/^([^:]+): /)[0], (rv =~ x/^[^:]+: (.*)$/s)[0]; } },\n"
            "    'SoapClient': sub (string t) { new SoapClient({'wsdl': t}); },\n"
            "    'SoapClientIo': sub (string t) { new SoapClientIo({'wsdl': t}); },\n"
            "    'SoapDataProvider': sub (string t) { new SoapDataProvider({'schema': t}); },\n"
            "    'getUriDocumentLocation()': sub (string t) { if (*string l = WSDLLib::getUriDocumentLocation(t)) { "
            "throw 'LOCATION', l; } new WebService(t); },\n};\n"
            "hash<auto> sub all(string text) {\n    hash<auto> rv = {};\n"
            "    foreach hash<auto> i in (ways.pairIterator()) {\n        code c = i.value;\n"
            "        rv{i.key} = load(auto sub () { c(text); });\n    }\n    return rv;\n}\n"
            "hash<string, list<auto>> r;\n"
            "foreach hash<auto> i in (parse_json(ReadOnlyFile::readTextFile('" + tmp.path
            + "/texts.json')).pairIterator()) {\n    r{i.key} = map all($1), i.value;\n}\nprintf('%s', make_json(r));\n";
        # each way gives the result of WebService::constructor() for the text
        hash<auto> r = parse_json(runChild(code, "QORE_TEST_WSDL_NAME=planted-name-value"));
        assertEq(keys before, keys r);
        foreach hash<auto> i in (r.pairIterator()) {
            foreach hash<auto> row in (i.value) {
                string name = i.key + ($# ? ", XML declaration" : "") + ": ";
                string want = remove row.WebService;
                assertEq(7, row.size(), name + "results");
                assertEq(-1, want.find("planted"), name + "WebService: no value");
                map assertEq(want, $1.value, name + $1.key), row.pairIterator();
            }
        }
        # white space and a byte order mark before a document without a declaration do no harm
        foreach string name in ("nothing", "newline", "space", "tab", "CRLF", "mixed", "byte order mark") {
            assertEq("loaded", r{name}[0].WebService, name);
        }
        assertEq("loaded", r{"byte order mark"}[1].WebService, "byte order mark, XML declaration");
    }

    invalidByteTest() {
        # a document with a byte that is not valid in its encoding is a document and no location
        string text = binary_to_string(binary("<a>") + <ff> + binary("</a>"), "UTF-8");
        assertNothing(WSDLLib::getUriDocumentLocation(text));
        assertEq(text, WSDLLib::getWSDL(text));
    }

    #! a text that is no document, but has a "<" or a line break, is not used as the path of a file
    damagedDocumentTest() {
        string document = replace(wsdl(""), "urn:x", "urn:$QORE_TEST_WSDL_NAME");
        hash<string, string> texts = {
            "text before": "x" + document,
            "line before": "HTTP/1.1 200 OK\n\n" + document,
            "legacy form": "file://x" + document,
            "file URI": "file:///x" + document,
            "element in the text": "see <a> $QORE_TEST_WSDL_NAME",
            "line feed": "$QORE_TEST_WSDL_NAME\nx.wsdl",
            "carriage return": "$QORE_TEST_WSDL_NAME\rx.wsdl",
            "line break at the end": "$QORE_TEST_WSDL_NAME.wsdl\n",
        };
        writeDocument("texts.json", make_json({"texts": texts, "document": document}));
        string code = "%requires json\n%requires SoapClient\n%requires SoapDataProvider\n%requires Logger\n" + LoadCode
            + "class Lines inherits LoggerAppender {\n    public { string text = ''; }\n"
            "    constructor() : LoggerAppender('lines') { open(); }\n"
            "    auto serializeImpl(LoggerEvent event) { return event.getMessage(); }\n"
            "    processEventImpl(int type, auto params) { text += sprintf('%y', params); }\n}\n"
            "string sub load(code c) { try { c(); } catch (hash<ExceptionInfo> ex) { return ex.err + ': ' "
            "+ ex.desc; } return 'loaded'; }\n"
            "our Lines lines();\nour Logger logger('test', LoggerLevel::getLevelAll());\n"
            "logger.addAppender(lines);\n"
            "our hash<string, code> ways = {\n"
            "    'getWSDL()': sub (string t) { WSDLLib::getWSDL(t); },\n"
            "    'getWebServiceFromUrl()': sub (string t) { WSDLLib::getWebServiceFromUrl(t); },\n"
            "    'getFileFromURL()': sub (string t) { WSDLLib::getFileFromURL(t); },\n"
            "    'getFileFromURL(), URL parts': sub (string t) { WSDLLib::getFileFromURL(t, {'path': t}); },\n"
            "    'getFileFromURL(), URL parts with a protocol': sub (string t) { WSDLLib::getFileFromURL("
            "'ftp://ignored', {'protocol': 'file', 'path': t}, 'http'); },\n"
            "    'WsdlPollOperation': sub (string t) { new WsdlPollOperation(t, NOTHING, NOTHING, logger); },\n"
            "    'SoapClient': sub (string t) { new SoapClient({'wsdl': t}); },\n"
            "    'SoapDataProvider': sub (string t) { new SoapDataProvider({'schema': t}); },\n};\n"
            "hash<auto> data = parse_json(ReadOnlyFile::readTextFile('" + tmp.path + "/texts.json'));\n"
            "hash<string, hash<auto>> r;\n"
            "foreach hash<auto> i in (data.texts.pairIterator()) {\n    foreach hash<auto> w in "
            "(ways.pairIterator()) {\n"
            "        code c = w.value;\n        r{i.key}{w.key} = load(auto sub () { c(i.value); });\n    }\n}\n"
            "string literal = 'data://' + data.document;\n"
            "try { r.handler.sync = WSDLLib::getFileFromURL(literal); } catch (hash<ExceptionInfo> ex) { "
            "r.handler.sync = ex.err; }\n"
            "printf('%s', make_json({'rows': r, 'log': lines.text}));\n";
        hash<auto> r = parse_json(runChild(code, "QORE_TEST_WSDL_NAME=planted-name-value"));
        *hash<auto> literal = remove r.rows.handler;
        assertEq(keys texts, keys r.rows);
        foreach hash<auto> i in (r.rows.pairIterator()) {
            assertEq(8, i.value.size(), i.key);
            foreach hash<auto> row in (i.value.pairIterator()) {
                string name = i.key + ", " + row.key;
                assertRegex("^WSDL-LOCATION-ERROR: ", row.value, name);
                assertEq(-1, row.value.find("planted"), name + ": no value");
                assertEq(-1, row.value.find("QORE_TEST_WSDL_NAME"), name + ": the error does not repeat the text");
            }
        }
        assertEq(-1, r.log.find("QORE_TEST_WSDL_NAME"), "the log does not repeat the text");
        # the handler of a scheme defines what its locations can have
        assertEq(document, literal.sync, "data:// with a document");
    }

    connectionDirectoryTest() {
        writeConnections();
        writeDocument("planted-name/own.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        writeDocument("planted-name/a$NAME.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        writeDocument("own.txt", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        writeDocument("variable.txt", wsdl('<xsd:import namespace="urn:own" schemaLocation="a$NAME.xsd"/>'));
        string code = "%requires json\n" + LoadCode + "hash<string, string> r;\n"
            "string own = ReadOnlyFile::readTextFile('" + tmp.path + "/own.txt');\n"
            "string variable = ReadOnlyFile::readTextFile('" + tmp.path + "/variable.txt');\n"
            "foreach string dir in (('$QORE_TEST_WSDL_NAME', '${QORE_TEST_WSDL_NAME}', '$(QORE_TEST_WSDL_NAME)', "
            "'planted-name')) {\n"
            "    hash<string, hash<auto>> opts = {'directory': {'def_path': 'conn://fs/' + dir}, "
            "'location': {'document_location': 'conn://fs/' + dir + '/x.wsdl'}};\n"
            "    foreach hash<auto> i in (opts.pairIterator()) {\n"
            "        r{dir + ', ' + i.key} = load_sync(own, i.value);\n"
            "        r{dir + ', ' + i.key + ', saved'} = load_saved(own, i.value);\n"
            "        r{dir + ', ' + i.key + ', variable in the document'} = load_sync(variable, i.value);\n    }\n}\n"
            "r.unset = load_sync(own, {'def_path': 'conn://fs/$QORE_TEST_WSDL_NONE'});\n"
            "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('string sub load(string t, hash<auto> o) { try { new WebService(t, o); } catch "
            "(hash<ExceptionInfo> ex) { return ex.err + \": \" + ex.desc; } return \"loaded\"; }', 'x');\n"
            "r.restricted = p.callFunction('load', own, {'def_path': 'conn://fs/$QORE_TEST_WSDL_NAME'});\n"
            "r{'restricted, location'} = p.callFunction('load', own, "
            "{'document_location': 'conn://fs/$QORE_TEST_WSDL_NAME/x.wsdl'});\n"
            "r.http = WSDLLib::getUriDocumentLocation('http://h/$QORE_TEST_WSDL_NAME') ?? 'none';\n"
            # a directory that is set after the creation is not expanded
            "try { XsdSchema s((), {}); s.def_path = '" + tmp.path + "/$QORE_TEST_WSDL_NAME'; s.addSchemaString('"
            + schema("urn:z", '<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>') + "'); "
            "r.member = 'loaded'; } catch (hash<ExceptionInfo> ex) { r.member = ex.err + ': ' + ex.desc; }\n"
            "printf('%s', make_json(r));\n";
        hash<auto> r = parse_json(runChild(code, connectionEnvironment()));
        assertRegex("^FILE-OPEN2-ERROR: .*\\$QORE_TEST_WSDL_NAME", remove r.member, "a member that is set later");
        assertEq("http://h/$QORE_TEST_WSDL_NAME", remove r.http, "nothing expands an HTTP location");
        foreach string key in ("unset", "restricted", "restricted, location") {
            string rv = remove r{key};
            assertNeq("loaded", rv, key);
            assertEq(-1, rv.find("planted"), key + ": no value: " + rv);
        }
        assertEq(4 * 2 * 3, r.size());
        foreach hash<auto> i in (r.pairIterator()) {
            if (i.key =~ /variable in the document$/) {
                assertRegex("^WSDL-LOCATION-ERROR: ", i.value, i.key);
            } else {
                assertEq("loaded", i.value, i.key);
            }
        }
    }

    # a document that restricted code adds to a lent object is resolved without the values of variables, and restored so
    lentDocumentRestoreTest() {
        # the directory that the variable names has a different document of the same name
        foreach hash<auto> i in ({"docs": "dep", "docs/planted-name": "other"}.pairIterator()) {
            writeDocument(i.key + "/lent.xsd", schema("urn:lent-dep", sprintf('<xsd:element name="%s" type="xsd:string"/>',
                i.value)));
        }
        writeDocument("own.txt", wsdl(""));
        writeDocument("lent.txt", schema("urn:lent",
            '<xsd:import namespace="urn:lent-dep" schemaLocation="lent.xsd"/>'));
        list<hash<auto>> options = (
            {"document_location": "file://docs/$QORE_TEST_WSDL_NAME/x.wsdl"},
            {"def_path": tmp.path + "/docs/$QORE_TEST_WSDL_NAME"},
        );
        string code = "%requires json\nlist<hash<auto>> r;\nchdir('" + tmp.path + "');\n"
            "string own = ReadOnlyFile::readTextFile('" + tmp.path + "/own.txt');\n"
            "string lent = ReadOnlyFile::readTextFile('" + tmp.path + "/lent.txt');\n"
            "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('string sub add(XsdSchema s, string t) { try { s.addSchemaString(t); } catch "
            "(hash<ExceptionInfo> ex) "
            "{ return ex.err + \": \" + ex.desc; } return \"loaded\"; }', 'lent');\n"
            "foreach hash<auto> o in (parse_json('" + make_json(options) + "')) {\n"
            "    foreach XsdSchema s in ((new XsdSchema((), o), new WebService(own, o))) {\n"
            "        hash<auto> h = {'add': p.callFunction('add', s, lent), 'names': "
            "s.getElementNames('urn:lent-dep')};\n"
            "        try { XsdSchema c = Serializable::deserialize(s.serialize()); h.restored = "
            "c.getElementNames('urn:lent-dep'); }\n"
            "        catch (hash<ExceptionInfo> ex) { h.restored = ex.err + ': ' + ex.desc; }\n"
            "        r += h;\n    }\n}\n"
            "printf('%s', make_json(r));\n";
        list<auto> r = parse_json(runChild(code, "QORE_TEST_WSDL_NAME=planted-name"));
        assertEq(4, r.size());
        foreach hash<auto> h in (r) {
            assertEq({"add": "loaded", "names": ("dep",), "restored": ("dep",)}, h, sprintf("%y", options[$# / 2]));
        }
    }

    documentLocationMemberTest() {
        writeConnections();
        foreach string dir in ("planted-name", "docs/planted-name") {
            writeDocument(dir + "/own.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        }
        writeDocument("own.txt", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        writeDocument("missing.txt", schema("urn:m", '<xsd:import namespace="urn:n" schemaLocation="missing.xsd"/>'));
        list<string> given = ("conn://fs/$QORE_TEST_WSDL_NAME/x.wsdl", "conn://fs/${QORE_TEST_WSDL_NAME}/x.wsdl",
            "file://docs/$QORE_TEST_WSDL_NAME/x.wsdl", "file://" + tmp.path + "/planted-name/x.wsdl");
        string code = "%requires json\nlist<hash<auto>> r;\nchdir('" + tmp.path + "');\n"
            "string own = ReadOnlyFile::readTextFile('" + tmp.path + "/own.txt');\n"
            "string missing = ReadOnlyFile::readTextFile('" + tmp.path + "/missing.txt');\n"
            "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('*string sub location(XsdSchema s) { return s.document_location; }\n"
            "string sub add(XsdSchema s, string t) { try { s.addSchemaString(t); } catch (hash<ExceptionInfo> ex) "
            "{ return ex.err + \": \" + ex.desc; } return \"loaded\"; }', 'lent');\n"
            "foreach string location in (parse_json('" + make_json(given) + "')) {\n"
            "    WebService ws(own, {'document_location': location});\n"
            "    WebService saved = Serializable::deserialize(ws.serialize());\n"
            "    XsdSchema s((), {'document_location': location});\n"
            "    hash<auto> h = {'member': ws.document_location, 'saved': saved.document_location,\n"
            "        'schema': s.document_location, 'lent': p.callFunction('location', s)};\n"
            "    try { s.addSchemaString(missing); } catch (hash<ExceptionInfo> ex) { h.host = ex.err + ': ' + "
            "ex.desc; }\n"
            "    h.add = p.callFunction('add', s, missing);\n"
            "    r += h;\n}\n"
            "printf('%s', make_json(r));\n";
        list<auto> r = parse_json(runChild(code, connectionEnvironment()));
        assertEq(given.size(), r.size());
        foreach hash<auto> h in (r) {
            string location = given[$#];
            # the host's own document is resolved against the expanded location
            assertRegex("planted-name/missing\\.xsd", h.host, location + ": the host's document");
            foreach string key in ("member", "saved", "schema", "lent") {
                assertEq(location, h{key}, location + ": " + key);
            }
            assertNeq("loaded", h.add, location);
            if (location =~ /\$/) {
                assertEq(-1, h.add.find("planted"), location + ": code that the object is lent to: " + h.add);
            }
        }
    }

    #! writes the module that has the child's named connection
    private writeConnections() {
        writeDocument("EnvTestConnections.qm", "%modern\n%requires ConnectionProvider\n"
            "module EnvTestConnections { version = '1.0'; desc = 'test'; author = 'test'; url = 'http://test'; }\n"
            "public ConnectionProvider::AbstractConnection sub get_mod_connection(string name) {\n"
            "    if (name == 'web') { return get_web_connection(); }\n"
            "    return new FilesystemConnection({'name': 'fs', 'desc': 'test', 'url': 'file://' + "
            "getenv('QORE_TEST_WSDL_DIR'), 'opts': {}});\n}\n"
            "public ConnectionProvider::AbstractConnection sub get_web_connection() {\n"
            "    return new HttpConnection({'name': 'web', 'desc': 'test', 'url': 'http://127.0.0.1:1', "
            "'opts': {}});\n}\n"
            "public *hash<string, ConnectionProvider::AbstractConnection> sub get_mod_connections() {\n"
            "    hash<string, ConnectionProvider::AbstractConnection> rv();\n    rv.fs = get_mod_connection('fs');\n"
            "    rv.web = get_web_connection();\n"
            "    return rv;\n}\n");
    }

    #! the environment of a child that uses the connection
    private string connectionEnvironment() {
        return sprintf("QORE_CONNECTION_PROVIDERS='%s/EnvTestConnections.qm' QORE_TEST_WSDL_DIR='%s' "
            "QORE_TEST_WSDL_NAME=planted-name", tmp.path, tmp.path);
    }

    #! runs code with the module in a process of its own and returns its output
    private string runChild(string code, string env) {
        writeDocument("child.q", "%modern\n%prepend-module-path \"" + get_script_dir() + "../qlib\"\n%requires WSDL\n"
            + code);
        return trim(backquote(sprintf("%s '%s' -b '%s/child.q'", env, QORE_ARGV[0], tmp.path)));
    }

    savedObjectTest() {
        # an object that is restored in a process with another environment, without its files
        string dir = tmp.path + "/saved";
        writeDocument("saved/s.xsd", schema("urn:own", '<xsd:element name="own" type="xsd:string"/>'));
        string text = wsdl('<xsd:import namespace="urn:own" schemaLocation="s.xsd"/>');
        writeDocument("saved.wsdl", text);
        string xsd = schema("urn:z", '<xsd:import namespace="urn:own" schemaLocation="s.xsd"/>');
        writeDocument("saved.xsd", xsd);
        foreach hash<auto> i in ({"WebService": "saved.wsdl", "XsdSchema": "saved.xsd"}.pairIterator()) {
            string file = tmp.path + "/" + i.value;
            string out = runChild(sprintf("%s o(ReadOnlyFile::readTextFile('%s'), {'def_path': '$QORE_TEST_WSDL_DIR'});\n"
                "File f(); f.open2('%s.bin', O_CREAT | O_WRONLY | O_TRUNC, 0600); f.write(o.serialize());\n"
                "printf('saved');\n", i.key, file, file), sprintf("QORE_TEST_WSDL_DIR='%s'", dir));
            assertEq("saved", out, i.key);
            rename(dir, dir + "-moved");
            on_exit rename(dir + "-moved", dir);
            out = runChild(sprintf("object o = Serializable::deserialize(ReadOnlyFile::readBinaryFile('%s.bin'));\n"
                "printf('%%s', o.className());\n", file), "QORE_TEST_WSDL_DIR=/other");
            assertEq(i.key, out, i.key + ": restored with another environment");
        }
    }

    # the location of the document is not expanded again when the object is restored: with another value of the
    # variable it would give another document
    savedLocationTest() {
        writeConnections();
        foreach string name in (("first", "second")) {
            foreach string dir in ((name, "docs/" + name)) {
                writeDocument(dir + "/own.xsd", schema("urn:own",
                    sprintf('<xsd:element name="own-%s" type="xsd:string"/>', name)));
                writeDocument(dir + "/later.xsd", schema("urn:later",
                    sprintf('<xsd:element name="later-%s" type="xsd:string"/>', name)));
            }
        }
        string own = '<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>';
        writeDocument("root.wsdl", wsdl(own));
        writeDocument("root.xsd", schema("urn:r", own));
        writeDocument("add.xsd", schema("urn:a", '<xsd:import namespace="urn:later" schemaLocation="later.xsd"/>'));
        foreach string name in (("first", "$QORE_TEST_WSDL_NAME")) {
            string kind = name =~ /^\$/ ? "written" : name;
            writeDocument("h/" + name + "/own.xsd",
                schema("urn:own", sprintf('<xsd:element name="own-%s" type="xsd:string"/>', kind)));
            writeDocument("h/" + name + "/later.xsd",
                schema("urn:later", sprintf('<xsd:element name="later-%s" type="xsd:string"/>', kind)));
        }
        # the elements of the document that was loaded, and of one that is added after the restore: that is read
        # below the location that was used, which for a URL is the text; "old" had the values in it
        hash<string, hash<auto>> locations = {
            "file://docs/$QORE_TEST_WSDL_NAME/x.wsdl": {
                "new": ("own-first", "later-first"),
                "old": ("own-first", "later-first"),
            },
            "conn://fs/$QORE_TEST_WSDL_NAME/x.wsdl": {
                "new": ("own-first", "later-second"),
                "old": ("own-first", "later-first"),
                "text": ("own-first", "later-second"),
            },
            "x-test://h/$QORE_TEST_WSDL_NAME/x.wsdl": {
                "new": ("own-written", "later-written"),
                "old": ("own-first", "later-first"),
                "text": ("own-written", "later-written"),
            },
        };
        string env = connectionEnvironment() + " QORE_TEST_WSDL_NAME=";
        string files = "%requires json\n" + HandlerCode + sprintf("chdir('%s');\n", tmp.path);
        # old: as version 0.5.10 before this change saved it, with the values in the public member and in all locations
        # text: as version 0.5.9 saved a URL, with the text as given
        string save = files + "auto sub with_values(auto v) {\n    switch (v.typeCode()) {\n"
            "        case NT_STRING: return replace(replace(v, '$QORE_TEST_WSDL_NAME', 'first'), 'own-written', "
            "'own-first');\n"
            "        case NT_LIST: return map with_values($1), v;\n"
            "        case NT_HASH: {\n            hash<auto> rv = v;\n"
            "            foreach string key in (keys rv) {\n"
            "                string name = with_values(key);\n                auto value = with_values(rv{key});\n"
            "                if (name != key) { remove rv{key}; }\n                rv{name} = value;\n            }\n"
            "            return rv;\n        }\n    }\n    return v;\n}\n"
            "int index = 0;\nforeach string location in (parse_json('" + make_json(keys locations) + "')) {\n"
            "    hash<auto> opts = {'document_location': location};\n"
            "    WebService ws(ReadOnlyFile::readTextFile('root.wsdl'), opts);\n"
            "    XsdSchema xsd(ReadOnlyFile::readTextFile('root.xsd'), opts);\n"
            "    foreach hash<auto> i in ({'ws': ws, 'xsd': xsd}.pairIterator()) {\n"
            "        hash<SerializationInfo> data = i.value.serializeToData();\n"
            "        foreach string kind in (('new', 'old', 'text')) {\n"
            "            hash<SerializationInfo> d = data;\n"
            "            foreach string key in (select keys d._index, d._index{$1}.hasKey('_class_data')) {\n"
            "                if (kind == 'new' || !d._index{key}._class_data{'WSDL::XsdSchema'}) { continue; }\n"
            "                hash<auto> h = d._index{key}._class_data{'WSDL::XsdSchema'};\n"
            "                h.document_location = remove h.caller_location; remove h.given_options;\n"
            "                d._index{key}._class_data{'WSDL::XsdSchema'} = h;\n            }\n"
            # all but the options, which hold the location as given
            "            if (kind == 'old') {\n"
            "                foreach string key in (keys d._index) {\n"
            "                    hash<auto> entry = {} + d._index{key};\n"
            "                    if (entry._members.document_location) { continue; }\n"
            "                    foreach string part in (select ('_members', '_class_data', '_list'), entry{$1}) {\n"
            "                        d._index{key}{part} = with_values(entry{part});\n"
            "                    }\n                }\n            }\n"
            "            File f(); f.open2(sprintf('location-%d-%s-%s.bin', index, i.key, kind), "
            "O_CREAT | O_WRONLY | O_TRUNC, 0600);\n"
            "            f.write(Serializable::serialize(d));\n"
            "        }\n    }\n    ++index;\n}\nprintf('saved');\n";
        assertEq("saved", runChild(save, env + "first"));
        string load = "hash<auto> r;\nforeach string f in (glob('location-*.bin')) {\n"
            "    try {\n        auto o = Serializable::deserialize(ReadOnlyFile::readBinaryFile(f));\n"
            "        if (o.typeCode() == NT_HASH) { o = Serializable::deserialize(o); }\n"
            "        *string location = o.document_location;\n"
            "        *string own = o.getElementNames('urn:own')[0];\n"
            "        if (LATER) { o.addSchemaString(ReadOnlyFile::readTextFile('add.xsd')); }\n"
            "        r{f} = (location, own, o.getElementNames('urn:later')[0]);\n"
            "    } catch (hash<ExceptionInfo> ex) { r{f} = ex.err + ': ' + ex.desc; }\n}\n"
            "printf('%s', make_json(r));\n";
        hash<auto> later = parse_json(runChild(files + replace(load, "LATER", "True"), env + "second"));
        # the location of a file is used as saved, also if the variable has its own name as the value
        hash<auto> named = parse_json(runChild(files + replace(load, "LATER", "True"), env + "'$QORE_TEST_WSDL_NAME'"));
        foreach string name in (("ws-new", "ws-old", "xsd-new", "xsd-old")) {
            assertEq(((keys locations)[0], "own-first", "later-first"), named{"location-0-" + name + ".bin"}, name);
        }
        # a restored object needs neither the handler nor the connection of the location
        hash<auto> alone = parse_json(runChild("%requires json\n" + sprintf("chdir('%s');\n", tmp.path)
            + replace(load, "LATER", "False"),
            sprintf("QORE_CONNECTION_PROVIDERS= QORE_TEST_WSDL_NAME=second")));
        assertEq(18, later.size());
        foreach hash<auto> i in (later.pairIterator()) {
            list<string> name = i.key.substr(0, -4).split("-");
            string location = (keys locations)[name[1].toInt()];
            *list<auto> want = locations{location}{name[3]};
            # a file location was never saved as text
            if (want) {
                assertEq((location, want[0], want[1]), i.value, i.key);
                assertEq((location, want[0], NOTHING), alone{i.key}, i.key + ", without the handler");
            }
        }
    }

    # data of a WebService that was saved before the schema's options belonged to XsdSchema, by WSDL 0.5.7: a document
    # that imports own.xsd, with {"def_path": "data-old/first"}
    oldServiceTest() {
        string saved =
            "UVMAMS4yAAEHF1FvcmU6OlNlcmlhbGl6YXRpb25JbmZvBwMDBwhfbW9kdWxlcwQHAQMHBFdTREwDBwZfaW5kZXgA"
            "BwQDBwExAQcbUW9yZTo6SGFzaFNlcmlhbGl6YXRpb25JbmZvBwIDBwVfaGFzaAMHB15zdHJpbmcDBwhfbWVtYmVy"
            "cwAHAQMHCGRlZl9wYXRoAwcOZGF0YS1vbGQvZmlyc3QDBwEyAQcbUW9yZTo6SGFzaFNlcmlhbGl6YXRpb25JbmZv"
            "BwEDBwVfaGFzaAMHGl5oYXNoPDo6V1NETDo6U2VydmljZUluZm8+AwcBMwEHG1FvcmU6Okhhc2hTZXJpYWxpemF0"
            "aW9uSW5mbwcBAwcFX2hhc2gDBxheb2JqZWN0PDo6V1NETDo6QmluZGluZz4DBwEwAQcdUW9yZTo6T2JqZWN0U2Vy"
            "aWFsaXphdGlvbkluZm8HAgMHBl9jbGFzcwMHEFdTREw6OldlYlNlcnZpY2UDBwtfY2xhc3NfZGF0YQAHAQMHEFdT"
            "REw6OldlYlNlcnZpY2UABwcDBwR3c2RsAwgBZzxkZWZpbml0aW9ucyB4bWxucz0iaHR0cDovL3NjaGVtYXMueG1s"
            "c29hcC5vcmcvd3NkbC8iIHhtbG5zOnRucz0idXJuOngiIHhtbG5zOnhzZD0iaHR0cDovL3d3dy53My5vcmcvMjAw"
            "MS9YTUxTY2hlbWEiIHRhcmdldE5hbWVzcGFjZT0idXJuOngiIG5hbWU9IlMiPjx0eXBlcz48eHNkOnNjaGVtYSB0"
            "YXJnZXROYW1lc3BhY2U9InVybjppbiIgZWxlbWVudEZvcm1EZWZhdWx0PSJxdWFsaWZpZWQiPjx4c2Q6aW1wb3J0"
            "IG5hbWVzcGFjZT0idXJuOm93biIgc2NoZW1hTG9jYXRpb249Im93bi54c2QiLz48eHNkOmVsZW1lbnQgbmFtZT0i"
            "ZSIgdHlwZT0ieHNkOnN0cmluZyIvPjwveHNkOnNjaGVtYT48L3R5cGVzPjwvZGVmaW5pdGlvbnM+AwcJd3NkbF9o"
            "YXNoAwgAgDNiZjEwN2RlYTlhYWIzY2I4NGRjZDVjYWRjNzMwZDNlY2NkODBmNDE4ZGFhYmJiZWI0NGVkMzJmNTI5"
            "YjliYzJhNTM1MjA1NTYyMWQ4NGFiMWUwMWIwNjFlNjAzYjRmOGRlMTBiNzBkYTYyN2QyMmY2NTI3ZDg2ZmIyODU3"
            "ZmMxAwcEb3B0cwEHJFFvcmU6OkluZGV4ZWRPYmplY3RTZXJpYWxpemF0aW9uSW5mbwcBAwcGX2luZGV4AwcBMQMH"
            "Dmhhc190cnlfaW1wb3J0BgMHBG5hbWUDBxR1bm5hbWVkLXNvYXAtc2VydmljZQMHCHNlcnZpY2VzAQckUW9yZTo6"
            "SW5kZXhlZE9iamVjdFNlcmlhbGl6YXRpb25JbmZvBwEDBwZfaW5kZXgDBwEyAwcHYmluZGluZwEHJFFvcmU6Oklu"
            "ZGV4ZWRPYmplY3RTZXJpYWxpemF0aW9uSW5mbwcBAwcGX2luZGV4AwcBMwMHBV9kYXRhAQckUW9yZTo6SW5kZXhl"
            "ZE9iamVjdFNlcmlhbGl6YXRpb25JbmZvBwEDBwZfaW5kZXgDBwEw";
        writeDocument("data-old/first/own.xsd", schema("urn:own", '<xsd:element name="own-first" type="xsd:string"/>'));
        string code = "%requires json\n" + sprintf("chdir('%s');\n", tmp.path)
            + "try {\n    WebService ws = Serializable::deserialize(parse_base64_string('" + saved + "'));\n"
            "    WebService again = Serializable::deserialize(ws.serialize());\n"
            "    printf('%s', make_json((ws.opts, ws.getElementNames('urn:own'), again.getElementNames('urn:own'))));\n"
            "} catch (hash<ExceptionInfo> ex) { printf('%s', make_json(ex.err + ': ' + ex.desc)); }\n";
        list<auto> want = ({"def_path": "data-old/first"}, ("own-first",), ("own-first",));
        assertEq(want, parse_json(runChild(code, "")));
        # a document of the same name in the current directory is not taken for it
        writeDocument("own.xsd", schema("urn:own", '<xsd:element name="own-other" type="xsd:string"/>'));
        assertEq(want, parse_json(runChild(code, "")));
    }

    # FileLocationHandler expands no variables for the handler of another scheme, such as one that a program registers,
    # and for a connection that gives no file: the references of the document are resolved against the location as given
    otherHandlerTest() {
        writeConnections();
        # a document in a place of its own that references one below the location of the caller
        writeDocument("h/m/mid.xsd", schema("urn:mid", '<xsd:import namespace="urn:own" '
            'schemaLocation="x-test://h/$QORE_TEST_WSDL_NAME/own.xsd"/>'));
        writeDocument("h/m/mid.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" targetNamespace="urn:mid">'
            '<import namespace="urn:part" location="x-test://h/$QORE_TEST_WSDL_NAME/part.wsdl"/></definitions>');
        # names of directories, and the two locations of the caller
        foreach string name in (("$QORE_TEST_WSDL_NAME", "${QORE_TEST_WSDL_NAME}", "planted-name")) {
            writeDocument("h/" + name + "/below/up.wsdl",
                wsdl('<xsd:import namespace="urn:own" schemaLocation="../own.xsd"/>'));
            # the same through the import of a WSDL document
            writeDocument("h/" + name + "/part.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" '
                'targetNamespace="urn:part"><types>' + schema("urn:pt",
                    '<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>') + '</types></definitions>');
            writeDocument("h/" + name + "/import.wsdl",
                wsdl("", '<import namespace="urn:part" location="part.wsdl"/>'));
            writeDocument("h/" + name + "/import-nested.wsdl",
                wsdl("", '<import namespace="urn:mid" location="x-test://h/m/mid.wsdl"/>'));
            writeDocument("h/" + name + "/nested.wsdl",
                wsdl('<xsd:import namespace="urn:mid" schemaLocation="x-test://h/m/mid.xsd"/>'));
            writeDocument("h/" + name + "/own.xsd", schema("urn:own", sprintf('<xsd:element name="%s" '
                'type="xsd:string"/>', name =~ /^\$/ ? "written" : "expanded")));
            foreach hash<auto> i in ({
                "r": "own.xsd",
                "up": "../$QORE_TEST_WSDL_NAME/own.xsd",
                "same": "x-test://h/$QORE_TEST_WSDL_NAME/own.xsd",
                "other": "x-test://h/x/${QORE_TEST_WSDL_NAME}/own.xsd",
                "below": "$HOME/own.xsd",
            }.pairIterator()) {
                writeDocument("h/" + name + "/" + i.key + ".wsdl",
                    wsdl(sprintf('<xsd:import namespace="urn:own" schemaLocation="%s"/>', i.value)));
            }
        }
        string code = "%requires json\n" + HandlerCode +
            "auto sub names(code c) {\n    try {\n        return c().getElementNames('urn:own');\n"
            "    } catch (hash<ExceptionInfo> ex) {\n        return ex.err;\n    }\n}\n"
            "hash<auto> r;\nforeach string dir in (('$QORE_TEST_WSDL_NAME', '${QORE_TEST_WSDL_NAME}')) {\n"
            "foreach string name in (('r', 'up', 'below/up', 'same', 'nested', 'import', 'import-nested', 'other', "
            "'below')) {\n"
            "    string location = 'x-test://h/' + dir + '/' + name + '.wsdl';\n"
            "    r{dir + ' ' + name} = (names(WebService sub () { return WSDLLib::getWebServiceFromUrl(location); }),\n"
            "        names(WebService sub () {\n            WsdlPollOperation op(location);\n"
            "            while (*hash<SocketPollInfo> info = op.continuePoll()) { Socket::poll((info,), 30s); }\n"
            "            return op.getOutput();\n        }),\n"
            "        names(WebService sub () {\n"
            "            return new WebService(WSDLLib::getFileFromURL(location), {'document_location': location});\n"
            "        }));\n}\n}\n"
            # the location that is asked for is the argument of the exception
            "foreach string name in (('web', 'fs')) {\n    try {\n"
            "        new WebService(ReadOnlyFile::readTextFile(getenv('QORE_TEST_WSDL_DIR') "
            "+ '/h/planted-name/r.wsdl'), {'async_only': True,\n            "
            "'document_location': 'conn://' + name + '/$QORE_TEST_WSDL_NAME/r.wsdl'});\n"
            "    } catch (hash<ExceptionInfo> ex) {\n        r{name} = ex.arg;\n    }\n}\n"
            # code that the object is lent to: its document names the variable that the location of the host has
            "XsdSchema host((), {'document_location': 'conn://fs/h/$QORE_TEST_WSDL_NAME/x.xsd'});\n"
            "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('string sub add(XsdSchema s, string t) { try { s.addSchemaString(t); } catch "
            "(hash<ExceptionInfo> ex) { return ex.err + \": \" + ex.desc; } return \"loaded\"; }', 'lent');\n"
            "r.lent = map p.callFunction('add', host, sprintf('<xsd:schema "
            "xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\" "
            "targetNamespace=\"urn:lent\"><xsd:import namespace=\"urn:own\" "
            "schemaLocation=\"%s\"/></xsd:schema>', $1)), "
            "('conn://fs/h/$QORE_TEST_WSDL_NAME/own.xsd', 'own.xsd');\n"
            # the location that is asked for with a relative reference of such code
            "XsdSchema shown((), {'document_location': 'conn://fs/h/$QORE_TEST_WSDL_NAME/x.xsd', 'async_only': "
            "True});\n"
            "Program p2(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p2.loadModule('WSDL');\n"
            "p2.parse('auto sub asked(XsdSchema s, string t) { try { s.addSchemaString(t); } catch "
            "(hash<ExceptionInfo> ex) { return ex.arg; } }', 'asked');\n"
            "string relative = '<xsd:schema xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\" "
            "targetNamespace=\"urn:lent\"><xsd:import namespace=\"urn:own\" "
            "schemaLocation=\"own.xsd\"/></xsd:schema>';\n"
            "r.asked = p2.callFunction('asked', shown, relative);\n"
            "try { shown.addSchemaString(relative); } catch (hash<ExceptionInfo> ex) { r.asked_host = ex.arg; }\n"
            # the text of the location is the base also for such code if the handler uses it as written
            "XsdSchema written((), {'document_location': 'x-test://h/$QORE_TEST_WSDL_NAME/x.xsd'});\n"
            "r.lent_written = p.callFunction('add', written, '<xsd:schema "
            "xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\" "
            "targetNamespace=\"urn:lent\"><xsd:import namespace=\"urn:own\" "
            "schemaLocation=\"own.xsd\"/></xsd:schema>');\n"
            # the value of the variable names another one: the connection reads the location as it reads any other
            "r.value = names(WebService sub () {\n    return new WebService(ReadOnlyFile::readTextFile("
            "getenv('QORE_TEST_WSDL_DIR') + '/h/planted-name/r.wsdl'), "
            "{'document_location': 'conn://fs/h/$QORE_TEST_WSDL_NAMES/r.wsdl'});\n});\n"
            "printf('%s', make_json(r));\n";
        hash<auto> r = parse_json(runChild(code, connectionEnvironment()
            + " QORE_TEST_WSDL_NAMES='$QORE_TEST_WSDL_NAME'"));
        assertEq(("expanded",), r.value, "a value that names a variable");
        assertRegex("^WSDL-LOCATION-ERROR: ", r.lent[0], "a document of code with a lent object");
        assertNeq("loaded", r.lent[1], "a relative reference of code with a lent object");
        assertEq("conn://fs/h//own.xsd", r.asked, "the variable has no value for code with a lent object");
        assertEq("conn://fs/h/$QORE_TEST_WSDL_NAME/own.xsd", r.asked_host, "the host's own relative reference");
        map assertEq(-1, $1.find("planted"), "no value: " + $1), r.lent;
        assertEq("loaded", r.lent_written, "a relative reference of code with a lent object, handler of a module");
        assertEq("conn://web/$QORE_TEST_WSDL_NAME/own.xsd", r.web, "a connection that gives no file");
        assertEq("conn://fs/$QORE_TEST_WSDL_NAME/own.xsd", r.fs, "a connection that gives a file");
        foreach string name in (("r", "below/up", "import", "nested", "import-nested", "up", "same", "other", "below")) {
            foreach string dir in (("$QORE_TEST_WSDL_NAME", "${QORE_TEST_WSDL_NAME}")) {
                # a variable is accepted only as the caller wrote it: the others of these have the first form
                bool accepted = inlist(name, ("r", "below/up", "import"))
                    || (!$# && inlist(name, ("up", "same", "nested", "import-nested")));
                auto want = accepted ? ("written",) : "WSDL-LOCATION-ERROR";
                assertEq((want, want, want), r{dir + " " + name}, dir + ", " + name);
            }
        }
    }

    # a variable of the caller is found also if the caller's location has dot segments; a variable that a
    # document writes
    # is refused also if it differs from the caller's only in its form
    referenceFormTest() {
        writeConnections();
        foreach hash<auto> i in ({
            "$QORE_TEST_WSDL_NAME": "plain",
            "${QORE_TEST_WSDL_NAME}": "braces",
            "$(QORE_TEST_WSDL_NAME)": "parentheses",
            "planted-name": "expanded",
            "$(A": "open",
            "$(A/B)": "slash",
        }.pairIterator()) {
            writeDocument("f/" + i.key + "/own.xsd",
                schema("urn:own", sprintf('<xsd:element name="%s" type="xsd:string"/>', i.value)));
            foreach hash<auto> doc in ({
                "r": "own.xsd",
                "up": "../$(QORE_TEST_WSDL_NAME)/own.xsd",
                "same": "x-test://f/$(QORE_TEST_WSDL_NAME)/own.xsd",
                "slash": "x-test://f/$(A/B)/own.xsd",
            }.pairIterator()) {
                writeDocument("f/" + i.key + "/" + doc.key + ".wsdl",
                    wsdl(sprintf('<xsd:import namespace="urn:own" schemaLocation="%s"/>', doc.value)));
            }
            writeDocument("f/" + i.key + "/part.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" '
                'targetNamespace="urn:part"><types>' + schema("urn:own", sprintf('<xsd:element name="%s" '
                'type="xsd:string"/>', i.value)) + '</types></definitions>');
            writeDocument("f/" + i.key + "/wsdl.wsdl",
                wsdl("", '<import namespace="urn:part" location="part.wsdl"/>'));
        }
        writeDocument("f/x/other.xsd", schema("urn:x", ""));
        string error = "WSDL-LOCATION-ERROR";
        hash<string, string> want = {
            "x-test://f/x/../$QORE_TEST_WSDL_NAME/r.wsdl": "plain",
            "x-test://f/x/../${QORE_TEST_WSDL_NAME}/r.wsdl": "braces",
            "x-test://f/./$QORE_TEST_WSDL_NAME/./r.wsdl": "plain",
            "x-test://f/./${QORE_TEST_WSDL_NAME}/r.wsdl": "braces",
            "conn://fs/f/x/../$QORE_TEST_WSDL_NAME/r.wsdl": "expanded",
            "conn://fs/f/x/../${QORE_TEST_WSDL_NAME}/r.wsdl": "expanded",
            "x-test://f/$(QORE_TEST_WSDL_NAME)/up.wsdl": "parentheses",
            "x-test://f/$(QORE_TEST_WSDL_NAME)/same.wsdl": "parentheses",
            "x-test://f/$(QORE_TEST_WSDL_NAME)/wsdl.wsdl": "parentheses",
            "x-test://f/${QORE_TEST_WSDL_NAME}/up.wsdl": error,
            "x-test://f/${QORE_TEST_WSDL_NAME}/same.wsdl": error,
            "x-test://f/$QORE_TEST_WSDL_NAME/up.wsdl": error,
            # the name of the variable begins in the part that is common to both and ends after it
            "x-test://f/$(A/r.wsdl": "open",
            "x-test://f/$(A/slash.wsdl": error,
        };
        string code = "%requires json\n" + HandlerCode + "auto sub names(code c) {\n"
            "    try {\n        return c().getElementNames('urn:own')[0];\n"
            "    } catch (hash<ExceptionInfo> ex) {\n        return ex.err;\n    }\n}\n"
            "hash<auto> r;\nforeach string location in (parse_json(ReadOnlyFile::readTextFile("
            "getenv('QORE_TEST_WSDL_DIR') + '/f/locations.json'))) {\n"
            "    r{location} = (names(WebService sub () { return WSDLLib::getWebServiceFromUrl(location); }),\n"
            "        names(WebService sub () {\n            WsdlPollOperation op(location);\n"
            "            while (*hash<SocketPollInfo> info = op.continuePoll()) { Socket::poll((info,), 30s); }\n"
            "            return op.getOutput();\n        }),\n"
            "        names(WebService sub () {\n"
            "            return new WebService(WSDLLib::getFileFromURL(location), {'document_location': location});\n"
            "        }),\n        names(WebService sub () {\n"
            "            return new WebService(WSDLLib::getFileFromURL(location), "
            "{'def_path': location.substr(0, location.rfind('/'))});\n        }));\n}\n"
            "printf('%s', make_json(r));\n";
        writeDocument("f/locations.json", make_json(keys want));
        hash<auto> r = parse_json(runChild(code, connectionEnvironment() + " QORE_TEST_WSDL_NAME=planted-name"));
        assertEq(want.size(), r.size());
        map assertEq(($1.value, $1.value, $1.value, $1.value), r{$1.key}, $1.key), want.pairIterator();
    }

    # a location with a variable is accepted in the options only: the members are public, and the object cannot know
    # whether its creator or code that it was lent to set them
    changedLocationTest() {
        writeConnections();
        foreach string name in (("$QORE_TEST_WSDL_NAME", "planted-name")) {
            writeDocument("c/" + name + "/own.xsd", schema("urn:own", sprintf(
                '<xsd:element name="%s" type="xsd:string"/>', name =~ /^\$/ ? "written" : "expanded")));
        }
        writeDocument("c/other/own.xsd", schema("urn:own", '<xsd:element name="other" type="xsd:string"/>'));
        string code = "%requires json\n" + HandlerCode
            + "string sub doc(string l) { return sprintf('<xsd:schema xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\" "
            "targetNamespace=\"urn:lent\"><xsd:import namespace=\"urn:own\" schemaLocation=\"%s\"/></xsd:schema>', "
            "l); }\n"
            "auto sub add(XsdSchema s, string l) { try { s.addSchemaString(doc(l)); return s.getElementNames('urn:own')"
            "[0]; } catch (hash<ExceptionInfo> ex) { return ex.err + ': ' + ex.desc; } }\n"
            "auto sub add_file(XsdSchema s, string l) { File f(); f.open2('" + tmp.path + "/changed.xsd', "
            "O_CREAT | O_WRONLY | O_TRUNC); f.write(doc(l)); f.close(); try { s.addSchemaFile('" + tmp.path
            + "/changed.xsd'); return s.getElementNames('urn:own')[0]; } catch (hash<ExceptionInfo> ex) { "
            "return ex.err + ': ' + ex.desc; } }\n"
            "const Other = 'x-test://c/other/x.xsd';\n"
            "const Service = '<definitions xmlns=\"http://schemas.xmlsoap.org/wsdl/\" xmlns:tns=\"urn:x\" "
            "targetNamespace=\"urn:x\"><message name=\"M\"/><portType name=\"P\"><operation name=\"op\">"
            "<input message=\"tns:M\"/></operation></portType></definitions>';\n"
            # the code that the objects are lent to sets a member, and the creator of the object adds the document
            "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('sub set(XsdSchema s, string name, *string l) { s{name} = l; } "
            "sub options(XsdSchema s, hash<auto> o) { s.document_location = o.document_location; s.def_path = "
            "o.def_path; "
            "s.opts = s.opts - \"document_location\" - \"def_path\" + o; } "
            "sub all_options(XsdSchema s, hash<auto> o) { s.opts = o; }', 'lent');\n"
            # also when the creator saves and restores the object afterwards
            "XsdSchema sub changed(XsdSchema s, string how, hash<auto> o, bool save) { p.callFunction(how, s, o); "
            "return save ? Serializable::deserialize(Serializable::serialize(s)) : s; }\n"
            "XsdSchema sub lent(XsdSchema s, string name, *string l) { p.callFunction('set', s, name, l); return s; }\n"
            "hash<auto> r;\n"
            "foreach string base in (('conn://fs/c/$QORE_TEST_WSDL_NAME', 'conn://fs/c/${QORE_TEST_WSDL_NAME}', "
            "'x-test://c/$QORE_TEST_WSDL_NAME')) {\n"
            "    string location = base + '/x.xsd';\n"
            "    foreach string l in (('own.xsd', base + '/own.xsd')) {\n"
            "        hash<auto> h;\n"
            "        XsdSchema a(()); a.document_location = location; h.refused.document_location = add(a, l);\n"
            "        XsdSchema b(()); b.def_path = base; h.refused.def_path = add(b, l);\n"
            "        XsdSchema c((), {'document_location': Other}); c.document_location = location;\n"
            "        h.refused.'instead of the option' = add(c, l);\n"
            "        h.refused.'lent, document_location' = add(lent(new XsdSchema(()), 'document_location', location), "
            "l);\n"
            "        h.refused.'lent, def_path' = add(lent(new XsdSchema(()), 'def_path', base), l);\n"
            "        h.refused.'lent, instead of the option' = add(lent(new XsdSchema((), "
            "{'document_location': Other}), 'document_location', location), l);\n"
            "        h.refused.'lent, directory of the option' = add(lent(new XsdSchema((), "
            "{'document_location': Other, 'def_path': base}), 'document_location', NOTHING), l);\n"
            # the options are public as well
            "        foreach string how in (('options', 'all_options')) {\n"
            "            foreach hash<auto> given in (({'document_location': location}, {'def_path': base})) {\n"
            "            foreach bool save in ((False, True)) {\n"
            "                string k = how + ', ' + given.firstKey() + (save ? ', saved' : '');\n"
            # a restored object without a location in the member uses its own option again
            "                string kind = how == 'options' && !save ? 'refused' : 'ignored';\n"
            "                h{kind}{'lent, ' + k} = add(changed(new XsdSchema(()), how, given, save), l);\n"
            "                h{kind}{'lent, with another option, ' + k} = add(changed(new XsdSchema((), "
            "{'document_location': Other}), how, given, save), l);\n"
            "                h{kind}{'lent, service, ' + k} = add(changed(new WebService(Service), how, given, "
            "save), l);\n"
            "            }\n            }\n        }\n"
            "        h.loaded.document_location = add(new XsdSchema((), {'document_location': location}), l);\n"
            "        h.loaded.def_path = add(new XsdSchema((), {'def_path': base}), l);\n"
            "        r{base}{l} = h;\n    }\n"
            # the reference of a document in a local file has the location that the option gave
            "    r{base}.file = add_file(new XsdSchema((), {'document_location': location}), base + '/own.xsd');\n"
            # a member without a variable replaces an option with one
            "    XsdSchema d((), {'document_location': location}); d.document_location = Other;\n"
            "    r{base}.replaced = add(d, 'own.xsd');\n"
            "    XsdSchema e((), {'def_path': base}); e.def_path = 'x-test://c/other'; "
            "r{base}.dir = add(e, 'own.xsd');\n"
            "}\nprintf('%s', make_json(r));\n";
        hash<auto> r = parse_json(runChild(code, connectionEnvironment() + " QORE_TEST_WSDL_NAME=planted-name"));
        assertEq(3, r.size());
        foreach hash<auto> i in (r.pairIterator()) {
            string want = i.key =~ /^conn/ ? "expanded" : "written";
            if (i.key =~ /^conn/) {
                # a document in a local file may not name a connection
                assertRegex("^WSDL-LOCATION-ERROR: a reference in a document names a connection, ", i.value.file,
                    i.key + ", document in a file");
            } else {
                # nor a location with the scheme of another handler
                assertRegex("^WSDL-LOCATION-ERROR: a reference in a document has a scheme that is not one of a "
                    "network address, ", i.value.file, i.key + ", document in a file");
            }
            assertEq("other", i.value.replaced, i.key + ", member without a variable");
            assertEq("other", i.value.dir, i.key + ", directory without a variable");
            foreach string location in (("own.xsd", i.key + "/own.xsd")) {
                hash<auto> h = i.value{location};
                assertEq({"document_location": want, "def_path": want}, h.loaded, i.key + ", " + location);
                assertEq(13, h.refused.size());
                foreach hash<auto> row in (h.refused.pairIterator()) {
                    string label = sprintf("%s, %s, %s", i.key, location, row.key);
                    assertRegex("^WSDL-LOCATION-ERROR: .*not in a member that is set later", row.value, label);
                    assertEq(-1, row.value.find("planted"), label + ": no value");
                }
                # only the public options were changed, which the object does not use for its locations
                assertEq(18, h.ignored.size());
                foreach hash<auto> row in (h.ignored.pairIterator()) {
                    string label = sprintf("%s, %s, %s", i.key, location, row.key);
                    assertRegex("^other$|^[A-Z0-9-]+: ", row.value, label);
                    assertEq(-1, row.value.find("planted"), label + ": no value");
                }
            }
        }
    }

    resolutionTest() {
        list<list<string>> rows = (
            # location of the document, reference, result
            ("x-test://h/${N}/r.wsdl", "own.xsd", "x-test://h/${N}/own.xsd"),
            ("x-test://h/${N}/r.wsdl", "../$(N)/own.xsd", "x-test://h/$(N)/own.xsd"),
            ("x-test://h/a/../${N}/./r.wsdl", "own.xsd", "x-test://h/${N}/own.xsd"),
            ("x-test://h/${N}/r.wsdl?v=${V}", "#part", "x-test://h/${N}/r.wsdl?v=${V}#part"),
            ("x-test://h/${N}/r.wsdl?v=${V}", "?v=$(V)", "x-test://h/${N}/r.wsdl?v=$(V)"),
            ("x-test://h/$(A)/${A}/${B}/r.wsdl", "../../$(A)/own.xsd", "x-test://h/$(A)/$(A)/own.xsd"),
            # texts that are like the ones that stand for the braces while the reference is resolved
            ("x-test://h/${N}/r.wsdl", "zq0xo/own.xsd", "x-test://h/${N}/zq0xo/own.xsd"),
            ("x-test://h/zq0xo/${N}/r.wsdl", "zq1xo/zq2xc.xsd", "x-test://h/zq0xo/${N}/zq1xo/zq2xc.xsd"),
            ("x-test://h/zq${zq0x}zq/r.wsdl", "own.xsd", "x-test://h/zq${zq0x}zq/own.xsd"),
            ("x-test://h/zq7x/${N}/zq12xo/r.wsdl", "zq3xzq13xo/zqzq14xc.xsd",
                "x-test://h/zq7x/${N}/zq12xo/zq3xzq13xo/zqzq14xc.xsd"),
            ("x-test://h/zq999999999999999999xo/${N}/r.wsdl", "zq99999999999999999999xo.xsd",
                "x-test://h/zq999999999999999999xo/${N}/zq99999999999999999999xo.xsd"),
            ("x-test://h/zq007xo/${N}/r.wsdl", "zq8xc.xsd", "x-test://h/zq007xo/${N}/zq8xc.xsd"),
            ("x-test://h/zq999999999999999999xo/${N}/r.wsdl", "zq1000000000000000000xo.xsd",
                "x-test://h/zq999999999999999999xo/${N}/zq1000000000000000000xo.xsd"),
            ("x-test://h/zq2xo/${N}/zq0xo/r.wsdl", "zq1xo.xsd", "x-test://h/zq2xo/${N}/zq0xo/zq1xo.xsd"),
        );
        foreach list<string> row in (rows) {
            assertEq(row[2], WSDLLib::resolveDocumentLocation(row[1], row[0]), row[0] + ", " + row[1]);
        }
        assertEq("x-test://h/${N}/own.xsd", WSDLLib::resolveLocation("own.xsd", "x-test://h/${N}"));
        assertEq("x-test://h/$(N)/own.xsd", WSDLLib::resolveLocation("../$(N)/own.xsd", "x-test://h/${N}"));
        assertEq("x-test://h/a/${N}", WSDLLib::getLocationBase("x-test://h/a/${N}/r.wsdl"));
        # the schemes that use a path as written take a URI only
        foreach string scheme in (("http", "https", "ftp", "rest")) {
            string location = scheme + "://h/${N}/r.wsdl";
            assertThrows("WSDL-LOCATION-ERROR", \WSDLLib::resolveDocumentLocation(), ("own.xsd", location), location);
        }
    }

    # version 0.5.9 saved no effective location, and the documents under the text of the location
    restrictedRestoreTest() {
        writeConnections();
        writeDocument("old/first/own.xsd", schema("urn:own", '<xsd:element name="own-first" type="xsd:string"/>'));
        writeDocument("old.wsdl", wsdl('<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        writeDocument("old.xsd", schema("urn:r", '<xsd:import namespace="urn:own" schemaLocation="own.xsd"/>'));
        string files = "%requires json\n" + sprintf("chdir('%s');\n", tmp.path);
        string save = files + "foreach string dir in (('$QORE_TEST_WSDL_NAME', '${QORE_TEST_WSDL_NAME}')) {\n"
            "    foreach hash<auto> opts in (({'document_location': 'conn://fs/old/' + dir + '/x.wsdl'}, "
            "{'def_path': 'conn://fs/old/' + dir})) {\n"
            "        WebService ws(ReadOnlyFile::readTextFile('old.wsdl'), opts);\n"
            "        XsdSchema xsd(ReadOnlyFile::readTextFile('old.xsd'), opts);\n"
            "        foreach object o in ((ws, xsd)) {\n"
            "            hash<SerializationInfo> d = o.serializeToData();\n"
            "            foreach string key in (select keys d._index, d._index{$1}.hasKey('_class_data')) {\n"
            "                if (!d._index{key}._class_data{'WSDL::XsdSchema'}) { continue; }\n"
            "                hash<auto> h = d._index{key}._class_data{'WSDL::XsdSchema'};\n"
            "                h -= ('caller_location', 'caller_base', 'given_options');\n"
            "                d._index{key}._class_data{'WSDL::XsdSchema'} = h;\n            }\n"
            "            File f(); f.open2(sprintf('restricted-%s-%s-%d.bin', dir =~ /{/ ? 'braces' : 'plain', "
            "(keys opts)[0], $#), O_CREAT | O_WRONLY | O_TRUNC, 0600);\n"
            "            f.write(Serializable::serialize(d));\n        }\n    }\n}\nprintf('saved');\n";
        assertEq("saved", runChild(save, connectionEnvironment() + " QORE_TEST_WSDL_NAME=first"));
        string load = files + "Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO); p.loadModule('WSDL');\n"
            "p.parse('auto sub load(binary b) {\n    try {\n        auto o = Serializable::deserialize(b);\n"
            "        if (o.typeCode() == NT_HASH) { o = Serializable::deserialize(o); }\n"
            "        return o.getElementNames(\"urn:own\")[0];\n"
            "    } catch (hash<ExceptionInfo> ex) { return ex.err + \": \" + ex.desc; }\n}', 'load');\n"
            "printf('%s', make_json(map {$1: p.callFunction('load', ReadOnlyFile::readBinaryFile($1))}, "
            "glob('restricted-*.bin')));\n";
        # neither the connection nor the value is needed
        hash<auto> r = parse_json(runChild(load, "QORE_CONNECTION_PROVIDERS= QORE_TEST_WSDL_NAME=second"));
        assertEq(8, r.size());
        map assertEq("own-first", $1.value, $1.key), r.pairIterator();
    }

    # a reference that leads back to the document itself gives the document of the caller; it is not read again
    rootReferenceTest() {
        writeDocument("docs/planted-name/part.wsdl", '<definitions xmlns="http://schemas.xmlsoap.org/wsdl/" '
            'targetNamespace="urn:p"><import namespace="urn:x" location="x.wsdl"/></definitions>');
        writeDocument("docs/planted-name/x.wsdl", "<not-read/>");
        writeDocument("root.wsdl", wsdl("", '<import namespace="urn:p" location="part.wsdl"/>'));
        string code = sprintf("chdir('%s');\n", tmp.path)
            + "WebService ws(ReadOnlyFile::readTextFile('root.wsdl'), "
            "{'document_location': 'file://docs/$QORE_TEST_WSDL_NAME/x.wsdl'});\n"
            "printf('%s', ws.getWSDL().find('urn:x') > 0 ? 'loaded' : 'other');\n";
        assertEq("loaded", runChild(code, "QORE_TEST_WSDL_NAME=planted-name"));
    }

    trustedTest() {
        assertTrue(home.size() > 1, "the test environment sets HOME");
        Program p(PO_NEW_STYLE);
        p.loadModule("WSDL");
        p.parse(Code + UriCode, "trusted");
        foreach string call in (Calls) {
            assertTrue(p.callFunction(call).find(home) >= 0, sprintf("%s(): the variable is expanded", call));
        }
        string uri = p.callFunction("fetch_uri");
        assertEq(-1, uri.find(home), "a file URI is not expanded");
        assertTrue(uri.find("$HOME") >= 0, "it is read as written");
    }

    restrictedTest() {
        Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO);
        p.loadModule("WSDL");
        p.parse(Code, "restricted");
        foreach string call in (Calls) {
            string rv = p.callFunction(call);
            assertEq(-1, rv.find(home), sprintf("%s(): no variable of the host: %y", call, rv));
        }
        assertEq("file:///x.wsdl", p.callFunction("normalize"), "the variable expands to an empty string");
        assertEq("file:///x.wsdl", p.callFunction("document"), "also for the document's location");
    }

    trustedApiTest() {
        assertTrue(home.size() > 1, "the test environment sets HOME");
        Program p(PO_NEW_STYLE);
        p.loadModule("WSDL");
        p.loadModule("SoapClient");
        p.parse(ApiCode, "trusted-api");
        foreach string call in (ApiCalls) {
            string rv = p.callFunction(call);
            assertTrue(rv.find(home) >= 0, sprintf("%s(): the variable is expanded: %y", call, rv));
        }
    }

    unsetTest() {
        assertFalse(exists ENV.QORE_TEST_9160_UNSET, "the variable is not set");
        Program p(PO_NEW_STYLE);
        p.loadModule("WSDL");
        p.parse(UnsetCode, "unset");
        assertEq("file:///x.wsdl", p.callFunction("normalize_unset"), "the variable expands to an empty string");
        assertEq("file:///x.wsdl", p.callFunction("document_unset"), "also for the document's location");
        foreach string call in ("fetch_unset", "fetch_bare_unset") {
            string rv = p.callFunction(call);
            assertRegex("^FILE-OPEN2-ERROR: .*/wsdl-env-test-/x\\.wsdl", rv, sprintf("%s(): the location was read: %y",
                call, rv));
        }
    }

    restrictedApiTest() {
        Program p(PO_NEW_STYLE | PO_NO_EXTERNAL_INFO);
        p.loadModule("WSDL");
        p.loadModule("SoapClient");
        p.parse(ApiCode, "restricted-api");
        foreach string call in (ApiCalls) {
            string rv = p.callFunction(call);
            assertEq(-1, rv.find(home), sprintf("%s(): no variable of the host: %y", call, rv));
            # Qore 3.0 names a file without its directory in the messages that restricted code gets; the variable is
            # part of the file's own name, so its value would show there too
            assertTrue(rv.find("wsdl-env-test--end.wsdl") >= 0, sprintf("%s(): the location was read with an empty "
                "variable: %y", call, rv));
        }
    }
}
