# -*- mode: qore; indent-tabs-mode: nil -*-
# the first SOAP requests of a test, with a time limit of their own
# Copyright (C) 2026 Qore Technologies, s.r.o.

/** Makes SOAP 1.1 and SOAP 1.2 requests to a server of its own; to be called in Test::globalSetUp()

    With a forced JIT mode, the code of the clients, of the SOAP handler and of the HTTP server is compiled when it is
    called first.  On a loaded host this takes longer than the time limits that the tests give their requests, which
    are there to end a test that hangs.  This is no part of what the tests check, so these requests, which run the same
    code, have a limit of their own, and the limits of the tests stay as they are.

    @param clients the names of the client classes that the test uses
*/
sub make_first_soap_requests(softlist<string> clients = "SoapClient") {
    const int FirstRequestLimit = 600000;

    SoapHeaderProcessor processor = auto sub (hash<auto> cx, hash<SoapNodeHeader> header) {
        throw SOAP_HEADER_FAULT, "a header fault", <SoapHeaderFaultInfo>{
            "message": "Failure",
            "part": "problem",
            "value": 1,
        };
    };
    SoapProcessingNode node(<SoapNodeOptions>{"processors": {"{urn:parts}Token": processor}});
    SoapHandler handler(new PermissiveAuthenticator(), NOTHING, False, NOTHING, node);
    string source = ReadOnlyFile::readTextFile(get_script_dir()
        + "/wsdl-interop/regressions/fault-bindings/literal.wsdl");
    # the same operation with a declared header and header fault, for the requests without a SOAP client
    string header_source = replace(source, '<w:input><s:body', '<w:input><s:header message="t:H" part="token"'
        + ' use="literal"><s:headerfault message="t:Failure" part="problem" use="literal"/></s:header><s:body');
    hash<string, WebService> services = {
        "s11": new WebService(source),
        "s12": new WebService(replace(source, SOAP_11_NS, SOAP_12_NS)),
        "h11": new WebService(header_source),
        "h12": new WebService(replace(header_source, SOAP_11_NS, SOAP_12_NS)),
    };
    foreach hash<auto> i in (services.pairIterator()) {
        handler.addMethod(i.value, i.value.getOperation("exchange"), auto sub (hash<auto> cx, auto value) {
            if (!value.left) {
                throw "FIRST-REQUEST", "a fault";
            }
            if (value.left == 3) {
                throw "Rejected", "a declared fault", 1;
            }
            return value;
        }, NOTHING, NOTHING, NOTHING, NOTHING, NOTHING, i.key, "B");
    }

    HttpServer server();
    on_exit server.stop();
    server.setDefaultHandler("soap", handler);
    server.addListener(<HttpListenerOptionInfo>{"node": "127.0.0.1", "service": 0});

    foreach hash<auto> i in (services.pairIterator()) {
        hash<auto> opts = {
            "url": sprintf("http://127.0.0.1:%d/%s", server.getListenerInfo(0).port, i.key),
            "timeout": FirstRequestLimit,
            "connect_timeout": FirstRequestLimit,
        };
        if (i.key =~ /^h/) {
            bool soap12 = i.key == "h12";
            HTTPClient client(opts + {"error_passthru": True});
            # an invalid message, an answer, an error, a declared fault, an invalid value, and a header fault; another
            # answer means that the code in question was not run
            int client_fault = soap12 ? 400 : 500;
            foreach hash<auto> req in (
                {"msg": "<invalid/>", "status": 500},
                {"msg": get_first_soap_request(soap12, "1"), "status": 200},
                {"msg": get_first_soap_request(soap12, "0"), "status": 500},
                {"msg": get_first_soap_request(soap12, "3"), "status": client_fault},
                {"msg": get_first_soap_request(soap12, "bad"), "status": client_fault},
                {
                    "msg": get_first_soap_request(soap12, "1", '<t:Token e:mustUnderstand="1">7</t:Token>'),
                    "status": client_fault,
                },
            ) {
                hash<auto> info;
                *string reply = client.post("", req.msg, {
                    "Content-Type": soap12 ? "application/soap+xml" : "text/xml",
                    "SOAPAction": "urn:exchange",
                }, \info);
                int status = info."response-headers".status_code;
                if (status != req.status) {
                    throw "FIRST-REQUEST-ERROR", sprintf("%s: status %d instead of %d for request %d: %s", i.key,
                        status, req.status, $# + 1, reply);
                }
                if (status >= 400) {
                    WSDLLib::getSOAPFaultInfo(reply, soap12);
                }
            }
            continue;
        }
        foreach string name in (clients) {
            object client = create_object(name, opts + {"wsdl": i.value});
            on_exit if (client.hasCallableMethod("close")) {
                client.close();
            }
            client.callOperation("exchange", {"left": 1, "right": 2});
            try {
                client.callOperation("exchange", {"left": 0, "right": 2});
            } catch (hash<ExceptionInfo> ex) {
                if (ex.err != "SOAP-SERVER-FAULT-RESPONSE") {
                    rethrow;
                }
            }
        }
    }
}

#! returns a request for the operation of the first requests
string sub get_first_soap_request(bool soap12, string left, string header = "") {
    return sprintf('<e:Envelope xmlns:e="%s" xmlns:t="urn:parts"><e:Header>%s</e:Header>'
        + '<e:Body><t:Left>%s</t:Left><t:Right>2</t:Right></e:Body></e:Envelope>',
        soap12 ? SOAP_12_ENV : SOAP_11_ENV, header, left);
}
