package sidewinder.client;

#if (macro || display)
import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;
#end
import haxe.io.BytesOutput;

#if (macro || display)
using haxe.macro.TypeTools;
using haxe.macro.ExprTools;
#end

/**
 * Auth modes supported by AutoClient.
 */
enum AutoClientAuthMode {
    None;
    ProjectSession;
    NodeSession;
    ControlPlaneService;
}

/**
 * Result of an auth preparation or refresh operation.
 */
enum AutoClientAuthResult {
    Success;
    Failure(error:Dynamic);
}

/**
 * Metadata for a pending request.
 */
typedef AutoClientRequest = {
    var method:String;
    var url:String;
    var headers:Map<String,String>;
    var body:Null<String>;
    var authMode:AutoClientAuthMode;
}

/**
 * Interface for pluggable auth providers.
 * Providers handle token management, concurrency, and refresh logic.
 */
interface IAutoClientAuthProvider {
    function prepareRequestAuth(request:AutoClientRequest, done:AutoClientAuthResult->Void):Void;
    function refreshRequestAuth(request:AutoClientRequest, done:AutoClientAuthResult->Void):Void;
}

/**
 * Registry to resolve auth providers based on auth mode.
 */
interface IAutoClientAuthProviderResolver {
    function resolve(authMode:AutoClientAuthMode):Null<IAutoClientAuthProvider>;
}

/**
 * Options for creating an AutoClient instance.
 */
typedef AutoClientOptions = {
    var baseUrl:String;
    @:optional var cookieJar:Dynamic;
    @:optional var projectKey:String;
    @:optional var projectId:String;
    @:optional var token:String;
    @:optional var authProviderResolver:IAutoClientAuthProviderResolver;
}

/**
 * Macro that generates an asynchronous client for a service interface annotated with @get/@post/@put/@delete.
 * Each interface method "foo" becomes "fooAsync" with signature:
 *   fooAsync(args..., onSuccess:RetType->Void, ?onError:Dynamic->Void):Void
 * Primitive return types are passed directly; JSON bodies are parsed for object/array types.
 */
class AutoClientAsync {
	// Global cookie jar shared by all async client instances
	/** Optional: fully qualified name of a host-provided trace recorder class (with a static `instance`). Null disables request tracing. */
	public static var traceRecorderClassName:String = null;

	public static var globalCookieJar:sidewinder.interfaces.ICookieJar = new sidewinder.data.CookieJar();

	/**
	 * Recursively walk dynamic JSON value and convert date-like strings to Date instances.
	 */
	public static function normalizeDates(v:Dynamic):Dynamic {
		if (v == null)
			return v;
		if (Std.isOfType(v, Array)) {
			var arr:Array<Dynamic> = cast v;
			for (i in 0...arr.length)
				arr[i] = normalizeDates(arr[i]);
			return arr;
		}
		if (Reflect.isObject(v) && !Std.isOfType(v, String)) {
			for (f in Reflect.fields(v)) {
				Reflect.setField(v, f, normalizeDates(Reflect.field(v, f)));
			}
			return v;
		}
		if (Std.isOfType(v, String)) {
			var s:String = cast v;
			var isoDateTime = ~/^\d{4}-\d{2}-\d{2}(T| )(\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})?$/;
			var isoDateOnly = ~/^\d{4}-\d{2}-\d{2}$/;
			if (isoDateTime.match(s) || isoDateOnly.match(s)) {
				try {
					return Date.fromString(s);
				} catch (e:Dynamic) {
					if (s.indexOf(' ') != -1) {
						var isoAttempt = StringTools.replace(s, ' ', 'T');
						try
							return Date.fromString(isoAttempt)
						catch (_:Dynamic) {}
					}
					return s;
				}
			}
			// Epoch milliseconds (13 digits)
			var epochMs = ~/^\d{13}$/;
			if (epochMs.match(s)) {
				var ms = Std.parseFloat(s);
				if (!Math.isNaN(ms))
					return Date.fromTime(ms);
			}
			return s;
		}
		return v;
	}

	public static macro function create(iface:Expr, baseUrl:Expr, ?cookieJar:Expr, ?apiKey:Expr, ?token:Expr):Expr {
		var options = macro {
			baseUrl: $baseUrl,
			cookieJar: $cookieJar,
			projectKey: $apiKey,
			token: $token,
			authProviderResolver: null
		};
		return _generateClient(iface, options);
	}

	public static macro function createWithOptions(iface:Expr, options:Expr):Expr {
		return _generateClient(iface, options);
	}

	#if (macro || display)
	private static function _generateClient(iface:Expr, optionsExpr:Expr):Expr {
		var ifaceName = switch (iface.expr) {
			case EConst(CIdent(s)): s;
			default:
				Context.error("Expected interface identifier", iface.pos);
				"";
		};
		var t = Context.getType(ifaceName);
		switch (t) {
			case TInst(clRef, _):
				var cl = clRef.get();
				if (!cl.isInterface)
					Context.error(cl.name + " is not an interface", iface.pos);
				var uniqueName = cl.name + "_AutoClientAsync_" + Std.string(Std.random(999999));
				var fields:Array<Field> = [];
				
				// options field
				fields.push({
					name: "options",
					access: [APublic],
					kind: FVar(macro :sidewinder.client.AutoClientAsync.AutoClientOptions, null),
					pos: Context.currentPos()
				});
				
				// constructor
				fields.push({
					name: "new",
					access: [APublic],
					kind: FFun({
						args: [
							{name: "options", type: macro :sidewinder.client.AutoClientAsync.AutoClientOptions}
						],
						expr: macro {
							this.options = options;
						},
						params: [],
						ret: null
					}),
					pos: Context.currentPos()
				});

				// helper doRequestAsync
				fields.push({
					name: "doRequestAsync",
					access: [APrivate],
					kind: FFun({
						args: [
							{name: "method", type: macro :String},
							{name: "path", type: macro :String},
							{name: "body", type: macro :Dynamic},
							{name: "authMode", type: macro :sidewinder.client.AutoClientAsync.AutoClientAuthMode},
							{name: "onData", type: macro :String->Void},
							{name: "onError", type: macro :Dynamic->Void}
						],
						params: [],
						ret: macro :Void,
						expr: macro {
							var _dispatch = function(fn:Void->Void) {
								#if (openfl || haxeui)
								haxe.ui.Toolkit.callLater(fn);
								#else
								fn();
								#end
							};
							var request:sidewinder.client.AutoClientAsync.AutoClientRequest = {
								method: method,
								url: options.baseUrl + path,
								headers: new Map<String, String>(),
								body: (body != null) ? haxe.Json.stringify(body) : null,
								authMode: authMode
							};
							
							var spanId:String = null;
							var reqStartTime = haxe.Timer.stamp();
							var recorderClass = (sidewinder.client.AutoClientAsync.traceRecorderClassName != null) ? Type.resolveClass(sidewinder.client.AutoClientAsync.traceRecorderClassName) : null;
							var recorderInstance:Dynamic = null;
							if (recorderClass != null) {
								recorderInstance = Reflect.getProperty(recorderClass, "instance");
								if (recorderInstance != null) {
									spanId = Reflect.getProperty(recorderInstance, "currentSpanId");
									Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiRequest"), [method, request.url, null, spanId]);
								}
							}

							var retryAttempted = false;
							var executeHttp:Void->Void = null;
							executeHttp = function() {
								trace('[AutoClientAsync] request method=' + request.method + ' url=' + request.url);

								#if openfl
								// Use openfl.net.URLLoader for all OpenFL targets (desktop + html5).
								// On desktop it prevents GC deadlocks; on html5 URLLoader wraps XHR and
								// correctly handles all HTTP methods including PATCH/PUT/DELETE.
								var req = new openfl.net.URLRequest(request.url);
								req.method = request.method;
								req.requestHeaders.push(new openfl.net.URLRequestHeader("Accept", "application/json"));
								if (request.body != null) {
									req.requestHeaders.push(new openfl.net.URLRequestHeader("Content-Type", "application/json"));
									req.data = request.body;
								}
								
								if (options.projectKey != null && options.projectKey != "" && request.url.indexOf("/v1/auth/") == -1) {
									req.requestHeaders.push(new openfl.net.URLRequestHeader("X-Project-Key", options.projectKey));
								}

								if (options.projectId != null && options.projectId != "" && request.url.indexOf("/v1/auth/") == -1) {
									req.requestHeaders.push(new openfl.net.URLRequestHeader("X-Project-Id", options.projectId));
								}

								// Apply external headers
								for (key in request.headers.keys()) {
									req.requestHeaders.push(new openfl.net.URLRequestHeader(key, request.headers.get(key)));
								}
								
								if (options.token != null && options.token != "" && !request.headers.exists("Authorization")) {
									req.requestHeaders.push(new openfl.net.URLRequestHeader("Authorization", "Bearer " + options.token));
								}
								
								var cookieJar:sidewinder.interfaces.ICookieJar = options.cookieJar;
								if (cookieJar != null) {
									var cookieHeader = cookieJar.getCookieHeader(request.url);
									if (cookieHeader != "") req.requestHeaders.push(new openfl.net.URLRequestHeader("Cookie", cookieHeader));
									
									if (!request.headers.exists("Authorization")) {
										for (c in cookieJar.getAllCookies()) {
											if (c.name == "platform_session_token" || c.name == "session_token") {
												req.requestHeaders.push(new openfl.net.URLRequestHeader("Authorization", "Bearer " + c.value));
												break;
											}
										}
									}
								}
								
								var loader = new openfl.net.URLLoader();

								var httpStatus = 0;
								loader.addEventListener(openfl.events.HTTPStatusEvent.HTTP_STATUS, function(e:openfl.events.HTTPStatusEvent) {
									httpStatus = e.status;
								});

								loader.addEventListener(openfl.events.Event.COMPLETE, function(_) {
									var rawData:String = Std.string(loader.data);
									var elapsed = Math.round((haxe.Timer.stamp() - reqStartTime) * 1000);
									if (httpStatus != 0 && (httpStatus < 200 || httpStatus >= 300)) {
										if (recorderInstance != null) {
											Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiError"), [method, request.url, httpStatus, rawData, null, elapsed, spanId]);
										}
										var errInfo = sidewinder.client.ClientErrorInfoParser.parse(httpStatus, rawData);
										_dispatch(function() {
											onError(errInfo);
										});
										return;
									}
									if (recorderInstance != null) {
										Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiResponse"), [method, request.url, httpStatus == 0 ? 200 : httpStatus, null, elapsed, spanId]);
									}
									// Defer UI mutations to next frame to avoid re-entrant HaxeUI modifications
									// during OpenFL URLLoader event dispatch / Cairo rendering pass (HashLink native).
									var capturedData = rawData;
									_dispatch(function() {
										onData(capturedData);
									});
								});

								loader.addEventListener(openfl.events.IOErrorEvent.IO_ERROR, function(e:openfl.events.IOErrorEvent) {
									var rawData:String = Std.string(loader.data);
									var elapsed = Math.round((haxe.Timer.stamp() - reqStartTime) * 1000);
									var errorMsg = e.text;
									if (errorMsg == null || errorMsg == "") {
										errorMsg = "HTTP request failed";
									}
									try {
										if (rawData != null && rawData != "") {
											var errJson = haxe.Json.parse(rawData);
											errorMsg = Reflect.field(errJson, "message") ?? errorMsg;
										}
									} catch (ex:Dynamic) {}
									
									if (recorderInstance != null) {
										Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiError"), [method, request.url, httpStatus != 0 ? httpStatus : 500, errorMsg, null, elapsed, spanId]);
									}
									// Defer UI mutations to next frame (same reason as COMPLETE handler above).
									// openfl's URLLoader dispatches IO_ERROR (not COMPLETE) for many non-2xx
									// responses (mirrors Flash semantics) -- if HTTP_STATUS already delivered a
									// real status by the time IO_ERROR fires, parse it the same structured way
									// as the COMPLETE-handler non-2xx branch above, instead of always reporting
									// a synthetic status of 0.
									var capturedError:sidewinder.client.ClientErrorInfo = (httpStatus != 0)
										? sidewinder.client.ClientErrorInfoParser.parse(httpStatus, rawData)
										: sidewinder.client.ClientErrorInfo.build(0, null, errorMsg);
									_dispatch(function() {
										onError(capturedError);
									});
								});
								
								loader.load(req);
								#else
								
								var h = new haxe.Http(request.url);
								h.setHeader("Accept", "application/json");
								if (request.body != null) {
									h.setHeader("Content-Type", "application/json");
									h.setPostData(request.body);
								}
								
								if (options.projectKey != null && options.projectKey != "" && request.url.indexOf("/v1/auth/") == -1) {
									h.setHeader("X-Project-Key", options.projectKey);
								}

								if (options.projectId != null && options.projectId != "" && request.url.indexOf("/v1/auth/") == -1) {
									h.setHeader("X-Project-Id", options.projectId);
								}

								// Apply external headers from request.headers
								for (key in request.headers.keys()) {
									h.setHeader(key, request.headers.get(key));
								}
								
								if (options.token != null && options.token != "" && !request.headers.exists("Authorization")) {
									h.setHeader("Authorization", "Bearer " + options.token);
								}
								
								#if (sys && !js && !html5)
								var cookieJar:sidewinder.interfaces.ICookieJar = options.cookieJar;
								if (cookieJar != null) {
									var cookieHeader = cookieJar.getCookieHeader(request.url);
									if (cookieHeader != "") h.setHeader("Cookie", cookieHeader);
									if (!request.headers.exists("Authorization")) {
										for (c in cookieJar.getAllCookies()) {
											if (c.name == "platform_session_token" || c.name == "session_token") {
												h.setHeader("Authorization", "Bearer " + c.value);
												break;
											}
										}
									}
								}
								#end

								var status = 0;
								h.onStatus = function(s:Int) status = s;
								
								h.onData = function(rawData:String) {
									if (status == 401 && !retryAttempted && authMode != None && options.authProviderResolver != null) {
										var provider = options.authProviderResolver.resolve(authMode);
										if (provider != null) {
											retryAttempted = true;
											trace('[AutoClientAsync] 401 Unauthorized (data), attempting refresh...');
											provider.refreshRequestAuth(request, function(result) {
												switch (result) {
													case Success:
														executeHttp();
													case Failure(err):
														_dispatch(function() {
															onError(err);
														});
												}
											});
											return;
										}
									}
									var elapsed = Math.round((haxe.Timer.stamp() - reqStartTime) * 1000);
									if (status != 0 && (status < 200 || status >= 300)) {
										if (recorderInstance != null) {
											Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiError"), [method, request.url, status, rawData, null, elapsed, spanId]);
										}
										var errInfo = sidewinder.client.ClientErrorInfoParser.parse(status, rawData);
										_dispatch(function() {
											onError(errInfo);
										});
										return;
									}
									if (recorderInstance != null) {
										Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiResponse"), [method, request.url, status, null, elapsed, spanId]);
									}
									_dispatch(function() {
										onData(rawData);
									});
								};
								
								h.onError = function(err:Dynamic) {
									if (status == 401 && !retryAttempted && authMode != None && options.authProviderResolver != null) {
										var provider = options.authProviderResolver.resolve(authMode);
										if (provider != null) {
											retryAttempted = true;
											trace('[AutoClientAsync] 401 Unauthorized (error), attempting refresh...');
											provider.refreshRequestAuth(request, function(result) {
												switch (result) {
													case Success:
														executeHttp();
													case Failure(err):
														_dispatch(function() {
															onError(err);
														});
												}
											});
											return;
										}
									}
									var elapsed = Math.round((haxe.Timer.stamp() - reqStartTime) * 1000);
									if (recorderInstance != null) {
										Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiError"), [method, request.url, status, Std.string(err), null, elapsed, spanId]);
									}
									var errInfo:sidewinder.client.ClientErrorInfo = status != 0
										? sidewinder.client.ClientErrorInfoParser.parse(status, Std.string(err))
										: sidewinder.client.ClientErrorInfo.build(0, null, Std.string(err));
									_dispatch(function() {
										onError(errInfo);
									});
								};

								var runRequest = function() {
									try {
										if (request.method == "GET" || request.method == "POST") {
											h.request(request.method == "POST");
										} else {
											// Use reflection to call customRequest to support PUT/DELETE on platforms that have it (HL/Cpp/etc)
											var customRequest = Reflect.field(h, "customRequest");
											if (customRequest != null) {
												var output = new haxe.io.BytesOutput();
												Reflect.callMethod(h, customRequest, [request.method == "PUT" || request.method == "POST", output, null, request.method]);
												h.onData(output.getBytes().toString());
											} else {
												h.request(request.method == "PUT" || request.method == "POST");
											}
										}
									} catch (e:Dynamic) {
										trace('[AutoClientAsync] Exception during request execution: ' + Std.string(e));
										trace(haxe.CallStack.toString(haxe.CallStack.exceptionStack()));
										var elapsed = Math.round((haxe.Timer.stamp() - reqStartTime) * 1000);
										if (recorderInstance != null) {
											Reflect.callMethod(recorderInstance, Reflect.field(recorderInstance, "recordApiError"), [method, request.url, null, "Exception: " + Std.string(e), null, elapsed, spanId]);
										}
										_dispatch(function() {
											onError(e);
										});
									}
								};

								runRequest();
								#end
							};

							// Handle initial auth preparation
							if (authMode != None && options.authProviderResolver != null) {
								var provider = options.authProviderResolver.resolve(authMode);
								if (provider != null) {
									provider.prepareRequestAuth(request, function(result) {
										switch (result) {
											case Success:
												executeHttp();
											case Failure(err):
												onError(err);
										}
									});
									return;
								}
							}
							
							executeHttp();
						}
					}),
					pos: Context.currentPos()
				});

				for (field in cl.fields.get()) {
					switch (field.kind) {
						case FMethod(_):
							var httpMethod = "";
							var path = "";
							var requiresAuth = false;
							var authModeExpr = macro sidewinder.client.AutoClientAsync.AutoClientAuthMode.None;

							// SIDEWINDER-CORE-HYGIENE-S1: the client now reads the SAME
							// @queryParam/@bodyParam vocabulary AutoRouter reads.
							//
							// Previously only the server honoured them, so the wire key was
							// matched by convention: the client always sent the ARGUMENT name.
							// For @queryParam("afterSequence", "after_sequence") the client sent
							// `afterSequence=` while the server read `after_sequence` -- the value
							// silently never arrived. Two live endpoints in a host application's
							// Shared/ were affected (IApplicationFollowUpExecutionApi's
							// afterSequence pagination and IAuthService's `q` admin search).
							//
							// argName -> wire key. Absent metadata keeps the previous behaviour.
							var queryWireNames = new Map<String, String>();
							// explicit body argument, overriding "first non-path param".
							var declaredBodyArg:Null<String> = null;

							for (m in field.meta.get()) {
								switch (m.name) {
									case "get", "post", "put", "patch", "delete":
										httpMethod = m.name.toUpperCase();
										if (m.params.length > 0) {
											var p = m.params[0];
											switch (p.expr) {
												case EConst(CString(s)): path = s;
												default: Context.error("Expected string literal in meta", p.pos);
											}
										}
									case "requiresAuth":
										requiresAuth = true;
										authModeExpr = macro sidewinder.client.AutoClientAsync.AutoClientAuthMode.ProjectSession;
									case "auth":
										if (m.params.length > 0) {
											var p = m.params[0];
											switch (p.expr) {
												case EConst(CIdent(s)):
													authModeExpr = macro sidewinder.client.AutoClientAsync.AutoClientAuthMode.$s;
												default: Context.error("Expected identifier in @auth", p.pos);
											}
										}
									case "queryParam":
										if (m.params.length == 2) {
											var argName = switch (m.params[0].expr) { case EConst(CString(v)): v; default: null; };
											var wireName = switch (m.params[1].expr) { case EConst(CString(v)): v; default: null; };
											if (argName != null && wireName != null)
												queryWireNames.set(argName, wireName);
										}
									case "bodyParam":
										if (m.params.length == 1) {
											var argName = switch (m.params[0].expr) { case EConst(CString(v)): v; default: null; };
											if (argName != null) declaredBodyArg = argName;
										}
									default:
								}
							}
							if (httpMethod == "" || path == "")
								continue; // skip unannotated
							switch (field.type) {
								case TFun(args, ret):
									var pathParamNames:Array<String> = [];
									for (segment in path.split("/"))
										if (StringTools.startsWith(segment, ":")) {
											var paramName = segment.substr(1);
											// Strip * prefix for catch-all params (e.g. :*slug -> slug)
											if (StringTools.startsWith(paramName, "*"))
												paramName = paramName.substr(1);
											pathParamNames.push(paramName);
										}
									var argDecls:Array<FunctionArg> = [];
									var renamed = new Map<String, String>();
									// A non-path `userId` param is always server-injected from the JWT.
									// It must never appear in the generated client signature, be used as the POST body,
									// or be serialised as a query param.  Path-param userId (e.g. /users/:userId) is
									// legitimate and must be kept.
									var userIdIsPathParam = pathParamNames.indexOf("userId") != -1;
									for (a in args) {
										if (a.name == "userId" && !userIdIsPathParam) {
											continue;
										}
										var newName = pathParamNames.indexOf(a.name) != -1 ? '_' + a.name : a.name;
										renamed.set(a.name, newName);
										// ListQuery params use Dynamic in the signature so callers can pass plain
										// dynobjs (e.g. from customDataLoader) without a runtime cast failure in HL.
										var _argTypeStr = TypeTools.toString(a.t);
										var _complexType:ComplexType = (_argTypeStr.indexOf("ListQuery") != -1)
											? TPath({pack: [], name: "Dynamic", params: []})
											: Context.toComplexType(a.t);
										argDecls.push({name: newName, type: _complexType, opt: a.opt});
									}
									// Runtime URL building: start from literal path, replace :param tokens using renamed args
									var bodyExprs:Array<Expr> = [];
									bodyExprs.push(macro var _p = $v{path});
									for (pp in pathParamNames) {
										var renamedIdent = renamed.get(pp);
										var identExpr:Expr = {expr: EConst(CIdent(renamedIdent)), pos: Context.currentPos()};
										bodyExprs.push(macro _p = StringTools.replace(_p, ":*" + $v{pp}, Std.string($identExpr)));
										bodyExprs.push(macro _p = StringTools.replace(_p, ":" + $v{pp}, Std.string($identExpr)));
									}
									// Determine body arg (first non-path, non-scalar param for POST/PUT/PATCH, skipping
									// non-path userId). A real request body in this codebase is always a typedef/anon
									// object (e.g. AcceptTimedChordRequest) -- a bare scalar/nullable-scalar trailing
									// arg (e.g. expectedRowVersion:Null<Int> for optimistic-concurrency routes) is
									// annotated @queryParam on the interface and must be sent as a query param, never
									// silently swallowed as a raw-JSON-number POST body that the server's @queryParam
									// binding can never see. See ISetlistService.addSong/archiveSetlist for the
									// real-world bug this fixes: expectedRowVersion was being sent as the POST body,
									// so the server always read expectedRowVersion as null from the query string and
									// rejected the request with "expectedRowVersion is required."
									function isScalarType(t:Type):Bool {
										var s = TypeTools.toString(t);
										s = ~/^Null<(.*)>$/.match(s) ? s.split("<")[1].split(">")[0] : s;
										return s == "Int" || s == "Float" || s == "Bool" || s == "String";
									}
									var bodyArg:Null<String> = null;
									if (httpMethod == "POST" || httpMethod == "PUT" || httpMethod == "PATCH") {
										// An explicit @bodyParam wins over "first non-path param".
										if (declaredBodyArg != null && renamed.exists(declaredBodyArg)) {
											bodyArg = renamed.get(declaredBodyArg);
										} else {
											for (a in args) {
												if (a.name == "userId" && !userIdIsPathParam) continue;
												// ...and a bare scalar / nullable-scalar arg is never the implicit body
												// either -- it is @queryParam on the interface. See the comment above.
												if (pathParamNames.indexOf(a.name) == -1 && !isScalarType(a.t)) {
													bodyArg = renamed.get(a.name);
													break;
												}
											}
										}
									}

									// Determine query params (args that are not path params and not the body arg)
									for (a in args) {
										if (pathParamNames.indexOf(a.name) == -1) {
											var renamedIdent = renamed.get(a.name);
											if (httpMethod != "GET" && (bodyArg == renamedIdent))
												continue;
											if (a.name == "userId" && !userIdIsPathParam)
												continue;

											var identExpr:Expr = {expr: EConst(CIdent(renamedIdent)), pos: Context.currentPos()};
											var argTypeStr = TypeTools.toString(a.t);
											if (argTypeStr.indexOf("ListQuery") != -1) {
												bodyExprs.push(macro {
													// Accept both ListQuery instances and plain Dynamic objects.
													// Typed cast (var __q:ListQuery) fails at runtime when a dynobj is passed.
													var __q:Dynamic = $identExpr;
													if (__q != null) {
														var __qPage:Dynamic = Reflect.field(__q, "page");
														if (__qPage != null) _p += (_p.indexOf("?") == -1 ? "?" : "&") + "page=" + __qPage;
														var __qPs:Dynamic = Reflect.field(__q, "pageSize");
														if (__qPs != null) _p += (_p.indexOf("?") == -1 ? "?" : "&") + "pageSize=" + __qPs;
														var __qS:Dynamic = Reflect.field(__q, "search");
														if (__qS != null) _p += (_p.indexOf("?") == -1 ? "?" : "&") + "search=" + StringTools.urlEncode(Std.string(__qS));
														var __qSb:Dynamic = Reflect.field(__q, "sortBy");
														if (__qSb != null) _p += (_p.indexOf("?") == -1 ? "?" : "&") + "sortBy=" + StringTools.urlEncode(Std.string(__qSb));
														var __qSd:Dynamic = Reflect.field(__q, "sortDir");
														if (__qSd != null) _p += (_p.indexOf("?") == -1 ? "?" : "&") + "sortDir=" + StringTools.urlEncode(Std.string(__qSd));
														// Serialize any extra fields (e.g. tenantId override) not in the standard set
														for (__qf in Reflect.fields(__q)) {
															if (__qf != "page" && __qf != "pageSize" && __qf != "search" && __qf != "sortBy" && __qf != "sortDir") {
																var __qfv:Dynamic = Reflect.field(__q, __qf);
																_p += (_p.indexOf("?") == -1 ? "?" : "&") + StringTools.urlEncode(__qf) + "=" + StringTools.urlEncode(Std.string(__qfv != null ? __qfv : ""));
															}
														}
													}
												});
											} else {
												// Wire key: @queryParam's second argument when declared,
												// otherwise the Haxe argument name (previous behaviour).
												var wireKey = queryWireNames.exists(a.name) ? queryWireNames.get(a.name) : a.name;
												bodyExprs.push(macro {
													var __v:Dynamic = $identExpr;
													if (__v != null) {
														_p += (_p.indexOf("?") == -1 ? "?" : "&") + $v{wireKey} + "=" + StringTools.urlEncode(Std.string(__v));
													}
												});
											}
										}
									}
									var bodyExpr:Expr = (bodyArg != null) ? macro $i{bodyArg} : macro null;
									var followedRet = Context.follow(ret);
									var retName = TypeTools.toString(followedRet);
									// Add async callback args
									// Special case void return: callback takes no parameters
									var voidType:ComplexType = TPath({pack: [], name: "Void", params: []});
									if (retName == "Void") {
										argDecls.push({name: "onSuccess", type: TFunction([], voidType)});
									} else {
										argDecls.push({name: "onSuccess", type: TFunction([Context.toComplexType(ret)], voidType)});
									}
									argDecls.push({name: "onFailure", type: macro :Dynamic->Void});

									var parseExpr:Expr;
									if (retName == "Void") {
										parseExpr = macro {trace('[AutoClientAsync] parse void response'); onSuccess();};
									} else if (retName == "Int") {
										parseExpr = macro {
											trace('[AutoClientAsync] parse Int raw=' + rawData);
											var parsed = Std.parseInt(rawData);
											onSuccess(parsed == null ? 0 : parsed);
										};
									} else if (retName == "Float") {
										parseExpr = macro {trace('[AutoClientAsync] parse Float raw=' + rawData); onSuccess(Std.parseFloat(rawData));};
									} else if (retName == "Bool") {
										parseExpr = macro {
											var s = rawData;
											trace('[AutoClientAsync] parse Bool raw=' + s);
											if (s == "true" || s == "1") {
												onSuccess(true);
											} else if (s == "false" || s == "0" || s == null || s == "") {
												onSuccess(false);
											} else {
												try {
													var json = haxe.Json.parse(s);
													if (Reflect.hasField(json, "success")) {
														onSuccess(Reflect.field(json, "success"));
													} else {
														onSuccess(false);
													}
												} catch (e:Dynamic) {
													onSuccess(false);
												}
											}
										};
									} else if (retName == "String") {
										parseExpr = macro {trace('[AutoClientAsync] pass String raw length=' + (rawData == null ? 0 : rawData.length)); onSuccess(rawData);};
									} else {
										parseExpr = macro {
											if (rawData == null || rawData == "") {
												trace('[AutoClientAsync] empty JSON body');
												onSuccess(null);
											} else {
												try {
													trace('[AutoClientAsync] parsing JSON length=' + rawData.length);
													var raw = haxe.Json.parse(rawData);
													var converted = sidewinder.client.AutoClientAsync.normalizeDates(raw);
													
													// HashLink specific: verify array return if expected
													var isArr = $v{StringTools.startsWith(retName, "Array<")};
													if (isArr && converted != null && !Std.isOfType(converted, Array)) {
														trace('[AutoClientAsync] Expected array but got object, likely error response or login required');
														onFailure(Std.string(converted));
													} else {
														try {
															// Use untyped to avoid HashLink strict cast issues at the call site
															untyped onSuccess(converted);
														} catch (err:Dynamic) {
															trace('[AutoClientAsync] callback error ' + Std.string(err));
															trace(haxe.CallStack.toString(haxe.CallStack.exceptionStack()));
															onFailure(Std.string(err));
														}
													}
												} catch (e:Dynamic) {
													trace('[AutoClientAsync] JSON parse error ' + Std.string(e));
													onFailure(Std.string(e));
												}
											}
										};
									}
									bodyExprs.push(macro doRequestAsync($v{httpMethod}, _p, $bodyExpr, $authModeExpr, function(rawData:String) $parseExpr,
										function(e:Dynamic) onFailure(e)));
									var methodBody:Expr = {expr: EBlock(bodyExprs), pos: Context.currentPos()};
									fields.push({
										name: field.name + "Async",
										access: [APublic],
										kind: FFun({
											args: argDecls,
											params: [],
											ret: macro :Void,
											expr: methodBody
										}),
										pos: field.pos
									});
								default:
							}
						default:
					}
				}
				var uniqueClassName = uniqueName;
				var classDef:TypeDefinition = {
					pack: ["sidewinder"],
					name: uniqueClassName,
					pos: Context.currentPos(),
					meta: [],
					params: [],
					isExtern: false,
					kind: TDClass(null, [], false),
					fields: fields
				};
				Context.defineType(classDef);
				var typePath:TypePath = {pack: ["sidewinder"], name: uniqueClassName};
				return {expr: ENew(typePath, [optionsExpr]), pos: Context.currentPos()};
			case _:
				Context.error("Expected interface type", iface.pos);
				return macro null;
		}
	}

	/**
	 * Generates the structural type for AsyncClient<T> via @:genericBuild.
	 * Returns TAnonymous so the impl class satisfies it via Haxe structural typing —
	 * no unsafe casts or explicit implements needed.
	 */
	public static function buildAsyncClient():haxe.macro.ComplexType {
		var ifaceType:haxe.macro.Type = null;
		switch (Context.getLocalType()) {
			case TInst(_, [t]): ifaceType = t;
			default:
				Context.error("AsyncClient requires exactly one interface type parameter", Context.currentPos());
				return null;
		}

		var anonFields:Array<Field> = [];

		// options field — exposes baseUrl/token reconfiguration without Dynamic casts
		anonFields.push({
			name: "options",
			access: [],
			kind: FVar(macro :sidewinder.client.AutoClientAsync.AutoClientOptions, null),
			pos: Context.currentPos()
		});

		switch (Context.follow(ifaceType)) {
			case TInst(clRef, _):
				var cl = clRef.get();
				if (!cl.isInterface) {
					Context.error(cl.name + " is not an interface", Context.currentPos());
					return null;
				}
				for (field in cl.fields.get()) {
					switch (field.kind) {
						case FMethod(_):
							var httpMethod = "";
							var path = "";
							for (m in field.meta.get()) {
								switch (m.name) {
									case "get", "post", "put", "patch", "delete":
										httpMethod = m.name.toUpperCase();
										if (m.params.length > 0) {
											switch (m.params[0].expr) {
												case EConst(CString(s)): path = s;
												default:
											}
										}
									default:
								}
							}
							if (httpMethod == "" || path == "") continue;
							switch (field.type) {
								case TFun(args, ret):
									var pathParamNames:Array<String> = [];
									for (segment in path.split("/")) {
										if (StringTools.startsWith(segment, ":")) {
											var paramName = segment.substr(1);
											if (StringTools.startsWith(paramName, "*"))
												paramName = paramName.substr(1);
											pathParamNames.push(paramName);
										}
									}
									var userIdIsPathParam = pathParamNames.indexOf("userId") != -1;
									var argDecls:Array<FunctionArg> = [];
									for (a in args) {
										if (a.name == "userId" && !userIdIsPathParam) continue;
										var newName = pathParamNames.indexOf(a.name) != -1 ? '_' + a.name : a.name;
										// Use Dynamic for all non-callback params. Concrete types in a TAnonymous
										// structural type cause HL to insert coercions at the call boundary —
										// passing an anonymous object for a struct-typedef param throws
										// "Can't cast dynobj to X" at runtime. Dynamic avoids the coercion.
										// Callers with optional params (e.g. ?query) must pass explicit null so
										// Haxe doesn't confuse a callback with the query slot.
										argDecls.push({name: newName, type: macro :Dynamic, opt: a.opt});
									}
									var voidType:ComplexType = TPath({pack: [], name: "Void", params: []});
									var followedRet = Context.follow(ret);
									var retName = TypeTools.toString(followedRet);
									if (retName == "Void") {
										argDecls.push({name: "onSuccess", type: TFunction([], voidType), opt: false});
									} else {
										argDecls.push({name: "onSuccess", type: TFunction([Context.toComplexType(ret)], voidType), opt: false});
									}
									argDecls.push({name: "onFailure", type: macro :Dynamic->Void, opt: false});
									anonFields.push({
										name: field.name + "Async",
										access: [],
										kind: FFun({args: argDecls, params: [], ret: macro :Void, expr: null}),
										pos: field.pos
									});
								default:
							}
						default:
					}
				}
			default:
				Context.error("Expected interface type parameter", Context.currentPos());
		}
		return TAnonymous(anonFields);
	}
	#end
}

