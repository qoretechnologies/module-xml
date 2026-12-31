#!/usr/bin/env qore

# this program implements an HTTP server with an XML-RPC handler

%modern

# require qore >= 2.0 for modern syntax and Logger/HttpServerOptionInfo support
%requires qore >= 2.0

# require xml support
%requires xml

%requires XmlRpcHandler >= 1.0
%requires HttpServer >= 1.0
%requires Logger
%requires Mime >= 1.0

# default port for server
const DefaultPort = 8081;

const ApiMethods = (
    {
        "name": "^sys\\.shutdown$",
        "text": "sys.shutdown",
        "function": \shutdown(),
        "help": "shuts down this server",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.arrayOfStructsTest$",
        "text": "validator1.arrayOfStructsTest",
        "function": \arrayOfStructsTest(),
        "help": "the 'arrayOfStructsTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.countTheEntities$",
        "text": "validator1.countTheEntities",
        "function": \countTheEntities(),
        "help": "the 'countTheEntities' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.easyStructTest$",
        "text": "validator1.easyStructTest",
        "function": \easyStructTest(),
        "help": "the 'easyStructTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.echoStructTest$",
        "text": "validator1.echoStructTest",
        "function": \echoStructTest(),
        "help": "the 'echoStructTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.manyTypesTest$",
        "text": "validator1.manyTypesTest",
        "function": \manyTypesTest(),
        "help": "the 'manyTypesTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.nestedStructTest$",
        "text": "validator1.nestedStructTest",
        "function": \nestedStructTest(),
        "help": "the 'nestedStructTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
    {
        "name": "^validator1\\.simpleStructReturnTest$",
        "text": "validator1.simpleStructReturnTest",
        "function": \simpleStructReturnTest(),
        "help": "the 'simpleStructReturnTest' method as per the official XML-RPC validator specifications",
        "logopt": 0,
    },
);

our hash<auto> o;
our HttpServer http_server;

sub usage() {
    printf(
"usage: %s [options]
  -p,--port=arg     sets HTTP server port ([interface:]port)
  -h,--help         this help text
", basename(ENV."_" ?? "XmlRpcServerValidation.q"));
    exit(1);
}

sub process_command_line() {
    hash<auto> opts = {
        "port": "port,p=s",
        "help": "help,h",
    };

    GetOpt g(opts);
    o = g.parse(\ARGV);
    if (exists o{"_ERRORS_"}) {
        printf("%s\n", o{"_ERRORS_"}[0]);
        exit(1);
    }
    if (o.help || ARGV.size()) {
        usage();
    }

    if (!exists o.port) {
        o.port = DefaultPort;
    }
}

int sub arrayOfStructsTest(auto m, ...) {
    int c = 0;
    foreach hash<auto> elem in (argv) {
        c += elem.curly;
    }
    return c;
}

int sub countChar(string ch, string str) {
    int c = 0;
    for (int i = 0; i < strlen(str); ++i) {
        if (substr(str, i, 1) == ch) {
            ++c;
        }
    }
    return c;
}

hash<auto> sub countTheEntities(auto m, string str) {
    return {
        "ctLeftAngleBrackets": countChar("<", str),
        "ctRightAngleBrackets": countChar(">", str),
        "ctAmpersands": countChar("&", str),
        "ctApostrophes": countChar("'", str),
        "ctQuotes": countChar("\"", str),
    };
}

auto sub easyStructTest(auto m, hash<auto> s) {
    return s.moe + s.larry + s.curly;
}

hash<auto> sub echoStructTest(auto m, hash<auto> s) {
    return s;
}

# number, boolean, string, double, dateTime, base64
*list<auto> sub manyTypesTest(auto m, ...) {
    return argv;
}

auto sub moderateSizeArrayCheck(auto m, ...) {
    return argv[0] + argv[argv.size() - 1];
}

auto sub nestedStructTest(auto m, hash<auto> s) {
    return s."2000"."04"."01".moe + s."2000"."04"."01".larry + s."2000"."04"."01".curly;
}

hash<auto> sub simpleStructReturnTest(auto m, int n) {
    return {
        "times10": n * 10,
        "times100": n * 100,
        "times1000": n * 1000,
    };
}

string sub shutdown() {
    background stop();
    return "OK";
}

sub stop() {
    delete http_server;
}

sub main() {
    process_command_line();

    Logger logger("xmlrpc", LoggerLevel::getLevelInfo());
    logger.addAppender(new LoggerAppenderStdOut("stdout", new LoggerLayoutPattern("%d T%t [%p]: %m%n")));

    # start HTTP server
    http_server = new HttpServer(<HttpServerOptionInfo>{"logger": logger});
    http_server.addListeners(string(o.port), <HttpListenerOptionInfo>{});

    # add XML-RPC handler to HTTP server - will handle all requests with
    # URL RPC2* or content-type = "text/xml"
    http_server.setHandler("xmlrpc", "^RPC2", MimeTypeXml, new XmlRpcHandler(new AbstractAuthenticator(), ApiMethods));

    printf("HTTP Server listening on port '%s' for XML-RPC requests\n", o.port);
    # wait for the server to stop
    http_server.waitStop();
}

main();
