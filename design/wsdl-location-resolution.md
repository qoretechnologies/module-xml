# WSDL resource location resolution

Copyright (C) 2026 Qore Technologies, s.r.o.

`WSDLLib::resolveDocumentLocation(reference, document_location)` delegates to
Qore 3.0 `resolve_url(document_location, reference, RESOLVE_URL_STRICT)` for
[RFC 3986 section 5.2](https://www.rfc-editor.org/rfc/rfc3986#section-5.2).
The base includes the containing document's filename and query. For example,
resolving `?revision=2` against
`https://partner.example/contracts/orders.wsdl?revision=1` keeps the filename and
replaces the query.

The private typed URI record distinguishes an absent authority, query or fragment
from an explicitly empty component. Resolution preserves escaped octets, repeated
path separators and query/fragment text; only literal path dot segments are
removed. Qore owns component merging and dot-segment removal; module-xml retains only
component access needed by file interpretation, directory adapters and request
target construction. All state is local to the call. An absent base scheme,
unescaped ASCII spaces/control characters, malformed percent escapes, or a colon
in a relative first path segment raises `WSDL-LOCATION-ERROR`. Only Qore's
`RESOLVE-URL-ERROR` is translated; cancellation and other exceptions propagate.
Scheme-specific address validation belongs to retrieval.

`file`, `http`, `https` and `ftp` locations are RFC 3986 URIs and are always
validated strictly. A location with any other scheme belongs to the
`FileLocationHandler` registered for that scheme, which may define a syntax that is
not an RFC 3986 URI; for example the `resource://<service>:<file>` form has a
non-numeric "port". When such a location contains no unescaped spaces or control
characters but fails strict validation, `WSDLLib::isOpaqueDocumentLocation()` is
true and the location is an opaque document identity: it is retained (without its
fragment) as `document_location`, as a cache and alias key and in diagnostics, and is
not rejected when a WSDL or XSD is loaded. This applies equally to a
handler-reported effective location and to the requested location that stands in for
an unknown effective location. An opaque location has no directory:
`getLocationBase()` returns it unchanged, and directory identity comparisons do not
resolve it. Only references that do not depend on a base's structure resolve against
it: empty and fragment-only references (the same document) and absolute references
(RFC 3986 section 5.2.2), which are still validated strictly. Any other relative
reference raises `WSDL-LOCATION-ERROR` naming the reference and the opaque base when it
must be resolved, before any retrieval; a document without relative references never
needs its location as a base. An opaque absolute reference (for example an XSD
`schemaLocation` of `resource://<service>:<types.xsd>`) is used as given.

The existing `getLocationBase()` and `resolveLocation()` interface uses a directory
base. URL directory extraction discards the query and fragment before removing
the filename. Resolution handles root-relative paths using the URL authority and
network-path references using the base scheme. Repeated separators retain their
meaning. Bare filesystem paths still use filesystem directory and normalization
rules, including literal spaces in filenames. Calls without a base return the
location unchanged. A directory base does not retain a document filename; callers
requiring query-only or fragment-only document references must use the complete
URI interface.

Synchronous and asynchronous HTTP retrieval use FileLocationHandler 3.0 resource
results. The request target is the path and query without a fragment; an empty
path becomes `/`. A bound HTTP handler preserves configured client transport
options. `FileResourceInfo::effective_location` supplies the final document URI;
the configured client URL does not supply the post-redirect base. Generic
handlers can supply the same metadata. When the effective location is unknown,
the graph keeps the requested URI, including its filename and query.

`WSDLLib::getHTTP()`, both `getFileFromURL()` overloads and `getWSDL()` expose
optional output references for the effective URI and a flat map of requested
and redirect-hop URIs to the final URI. `getFileFromURL()` also returns the
corresponding directory through its existing output reference. For example,
`/current.wsdl` redirecting to `/v2/root.wsdl` causes a relative `types.xsd`
import to resolve to `/v2/types.xsd`. Inline XML has no retrieval metadata.

Service parsing receives the URI of the document declaring each service, including
imported documents. It resolves port address references with Qore `resolve_url()`
and `RESOLVE_URL_ENCODE`. This converts URI characters such as spaces and Unicode
to their encoded form while preserving existing escapes and explicit empty queries.
The source WSDL remains unchanged. Imported services use their own effective
retrieval URI, not the root document's URI; saved document contexts reproduce the
same addresses without fetching again. For example, an address `../api/` declared
at `https://partner.example/contracts/v2/service.wsdl` becomes
`https://partner.example/contracts/api/`.

Inline sources without a document URI retain their lexical port addresses. An
explicit SoapClient `url` option still selects the deployment endpoint. No
document base is invented from the client's retrieval configuration.

The loaders decode resource bytes using [RFC 7303 section 3.2](https://www.rfc-editor.org/rfc/rfc7303#section-3.2)
and XML encoding detection: a BOM takes precedence, followed by an explicit
transport charset, followed by the XML declaration/signature and UTF-8 default.
The BOM is removed and text is converted to UTF-8 once before XML parsing.
Local file text follows the same XML detection. Binary retrieval leaves bytes
unchanged. Encoding and transport errors propagate without retrying a failed
HTTP request through another handler. Custom schemes delegate their location
syntax to the registered handler; literal `data://` XML is not parsed as an
HTTP authority.

WSDL catalogs and schema caches index content by the fragment-free effective
URI. The alias map permits redirect cycles and alternate requested locations to
reuse the same components. Every distinct import/include edge still validates
its namespace and mode. Fetching different content for an already retained
effective URI raises `WSDL-ERROR`; the asynchronous cache checks this before
replacing content. Failed schema additions roll back aliases with their other
source and declaration state. An asynchronous terminal error aborts its active
transport operation.

Saved graphs retain decoded XML sources and URI aliases, excluding response
headers and cookies. Reconstruction installs aliases before replaying imports,
so no redirect needs to be repeated. Older records without aliases use an empty
map. `WebService::getHash()` includes sorted alias pairs with dependency content;
`getWSDLHash()` remains the root source digest. State is per schema/construction,
and callers complete additions before sharing an object between threads.

File and URL loaders (`WSDLLib`, `SoapClient` and `WsdlPollOperation`) retain the
complete source URI in `XsdSchema::document_location`. Callers supplying XML
strings can set the `document_location` construction option explicitly. It takes
precedence over `def_path` for reference resolution. `getUriDocumentLocation()`
extracts this URI from a loader source, converting bare and legacy file paths to
absolute escaped file URIs. Inline XML has no inferred document URI.

Each external schema temporarily installs its own containing URI and restores
the caller's context on every exit. Resource keys omit fragments and retain
queries. Namespace checks still apply to every distinct reference, even when
bytes are reused. Previously stored fragment-bearing dependency/cache keys are
accepted when the canonical key is absent.

`XsdSourceInfo::location` retains the URI for each explicitly added source. Saved
schemas rebuild each source with its original URI and directory; saved services
first rebuild their original WSDL, then added sources, then restore their saved
active defaults. Local `addSchemaFile()` temporarily installs the file's URI and directory,
restoring the caller's URI even on failure. Older
saved source records without `location` use their retained directory.

Active schema identity consists of namespace, source bytes and the full URI when
available. A fallback directory does not affect that identity because it does
not participate in resolution. Sources supplied without a URI use their directory
instead; this also preserves cycle recognition for roots supplied as raw XML.

Local file retrieval uses FileLocationHandler 3.0
`AbstractFileLocationHandler::getPathFromFileUri()` and `getFileUri()` for the
absolute and `localhost` forms of
[RFC 8089 sections 2–4](https://www.rfc-editor.org/rfc/rfc8089#section-2):
`file:/srv/contracts/orders.wsdl`, `file:///srv/contracts/orders.wsdl` and
`file://localhost/srv/contracts/orders.wsdl` identify the same file. Scheme and
`localhost` matching are case insensitive; filename case is retained. The URI
is split before path octets are decoded once. A fragment is excluded from
retrieval and resource identity. Queries, malformed percent escapes, NUL octets
and missing absolute paths raise `WSDL-LOCATION-ERROR` before I/O. The WSDL adapter preserves its error category, strict character
policy and legacy literal path handling. Encoded spaces,
UTF-8 bytes, percent signs, hashes, question marks and plus signs name literal
filesystem characters; plus is not interpreted as a form-encoded space.

Bare paths and the existing `file://relative/path` interface use literal path
semantics and environment expansion. Other nonempty file authorities retain
that legacy relative-directory interpretation, rather than selecting a remote
host. Absolute URI paths do not expand environment variables. Resource keys
are absolute escaped file URIs without `localhost` or fragments; URI spelling
aliases share dependency bytes and cycle detection. Bare filenames containing
`#`, `?` or `%` are escaped when constructing the document URI, not parsed as
URI delimiters or decoded. For example, `/srv/contracts/order #1.wsdl` becomes
`file:///srv/contracts/order%20%231.wsdl`; an import of `types%20%231.xsd` then
loads the sibling `types #1.xsd`.

The synchronous loaders use the decoded local path directly. The asynchronous
loader translates its canonical file URI to the literal path interface of
`FileLocationHandler` only at the I/O boundary; its cache key remains a URI.
Local `try_import` callbacks receive the original unschemed reference even when
the resolved resource now has a canonical file URI. WSDL roots supplied inline
compare normalized containing directories when recognizing a root cycle.
All resource state is owned by the construction call; no process working-directory
change or shared cache is introduced.

## Where a reference may lead

A reference is judged by its resolved location and by the place that its own
document was read from, not by the place of the first document. The check is
made where a document is about to be read, before the blocking or the
non-blocking load, so documents that the caller supplied are not affected.

- A local file is accepted only if the document was read from a local file, or
  is a text that the caller gave without a location or a directory. A location
  without `://` after its scheme is the path of a file for
  `FileLocationHandler`.
- A named connection (`conn://name/path`) is accepted only if the document was
  read through the same connection. The path may not begin with `/`, have a
  `.` or `..` segment (also in a query, as a connection can use the complete
  text as a path), a backslash, or an escaped dot, slash or backslash. The
  segments of a relative reference are removed when it is resolved, and cannot
  lead above the connection.
- A location with any other scheme is accepted only if the document was read from
  the same object with the same scheme, or is a text that the caller gave
  without a location or a directory. The schemes of network addresses (`http`,
  `https`, `ftp`, `ftps`, `sftp`, `rest`, `rests`) and `data` are listed, not
  the ones to refuse, so that the scheme of a handler that is registered later
  is covered: such a location can name an object of the program or server
  (`resource://service:orders.wsdl`). The name of the object ends at the last
  colon, or without one at the first slash; the path is checked like the one of
  a connection, and also for an escaped colon.
- A filesystem connection reports the file that it read. The location of the
  connection is kept as the location of such a document instead, so that the
  references in it are read through the connection.
- The caller gives the name of a file to a filesystem connection as it is, so
  `conn://fs/p%20q/a.wsdl` is the file `p%20q/a.wsdl`. The location that is kept
  for the document is a URI (`conn://fs/p%2520q/a.wsdl`), and a reference in a
  document is a URI too: its path is decoded once when it is read, after the
  check of its place, and what is decoded is checked again (variables, read
  options). The location in the document, not the decoded one, is the base of
  the next references. Another connection gets the path as it is, as it is the
  path of a URL.
- A handler that does not report the location that it read (`ftp`, `ftps`,
  `sftp`, a handler registered by a program) leaves the location that was asked
  for, without its read options, as the location of the document. Without one
  the document would count as a text that the caller gave. The text in a `data:`
  location has no location.
- An HTTP connection reports the address on the server; the document then
  counts as one of the server, and may not name the connection.

The errors name the kind of the reference and not the address.
