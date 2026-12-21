/* YouTube extract used by the iOS bridge.
   Client order: WEB_EMBEDDED_PLAYER, then the m.youtube.com watch page.
   Ciphered URLs are sent to bsd2 with the page's player_ias script. */
(function (exports) {
  "use strict";

  var DESKTOP_UA =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:89.0) Gecko/20100101 Firefox/89.0";

  var CLIENTS = {
    web_embedded: {
      INNERTUBE_API_KEY: "AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w",
      INNERTUBE_HOST: "www.youtube.com",
      INNERTUBE_CONTEXT: {
        client: {
          clientName: "WEB_EMBEDDED_PLAYER",
          clientVersion: "2.20260708.00.00",
          clientScreen: "EMBED",
          hl: "en",
        },
        thirdParty: { embedUrl: "https://www.reddit.com/" },
        adSignalsInfo: {},
      },
      INNERTUBE_CONTEXT_CLIENT_NAME: 0,
      REQUIRE_JS_PLAYER: true,
    },
    youtubeweb_html_mobile: {
      INNERTUBE_API_KEY: "AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w",
      INNERTUBE_HOST: "m.youtube.com",
      INNERTUBE_CONTEXT: {
        client: {
          clientName: "MWEB",
          clientVersion: "2.20260115.01.00",
          userAgent:
            "Mozilla/5.0 (iPad; CPU OS 16_7_10 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1,gzip(gfe)",
          hl: "en",
        },
      },
      INNERTUBE_CONTEXT_CLIENT_NAME: 2,
      REQUIRE_JS_PLAYER: true,
      IS_HTML_PAGE: true,
    },
  };

  var mimeMap = {
    "3gpp": "3gp",
    "x-flv": "flv",
    "x-mp4-fragmented": "mp4",
    "x-ms-wmv": "wmv",
    mpegurl: "m3u8",
    "x-mpegurl": "m3u8",
    "vnd.apple.mpegurl": "m3u8",
    "dash+xml": "mpd",
    quicktime: "mov",
    mp2t: "ts",
    "x-wav": "wav",
  };
  var VideoEncodingFormat = [
    "avc1", "avc2", "avc3", "avc4", "vp9", "vp8", "hev1", "hev2",
    "h263", "h264", "mp4v", "hvc1", "av01", "theora",
  ];
  var AudioEncodingFormat = [
    "mp4a", "opus", "vorbis", "mp3", "aac", "ac-3", "ec-3", "eac3",
    "dtsc", "dtse", "dtsh", "dtsl",
  ];

  function getText(node) {
    if (!node) return "";
    if (node.simpleText) return node.simpleText;
    if (node.runs) return node.runs.map(function (run) { return run.text; }).join("");
    return "";
  }

  function videoIdFromURL(url) {
    var match = String(url || "").match(/(?:v=|\/)([0-9A-Za-z_-]{11})/);
    if (!match) throw new Error("matched regex search: video id");
    return match[1];
  }

  function parseQSL(query) {
    return String(query || "").split("&").reduce(function (out, part) {
      var bits = part.split("=");
      if (bits[0]) out[bits[0]] = bits[1];
      return out;
    }, {});
  }

  function mimetype2ext(mime) {
    if (!mime) return "";
    var known = { "audio/mp4": "m4a", "audio/mpeg": "mp3" };
    if (known[mime]) return known[mime];
    var sub = "";
    try {
      sub = mime.split("/")[1].split(";")[0].trim().toLowerCase();
    } catch (e) {}
    return mimeMap[sub] || sub;
  }

  function parseCodecs(codecs) {
    if (!codecs) return {};
    var vcodec = "";
    var acodec = "";
    var parts = String(codecs).trim().split(",").map(function (part) { return part.trim(); });
    for (var i = 0; i < parts.length; i++) {
      var name = parts[i].split(".")[0];
      if (VideoEncodingFormat.indexOf(name) >= 0) {
        if (!vcodec) vcodec = parts[i];
      } else if (AudioEncodingFormat.indexOf(name) >= 0) {
        if (!acodec) acodec = parts[i];
      }
    }
    if (vcodec || acodec) return { vcodec: vcodec, acodec: acodec };
    if (parts.length === 2) return { vcodec: parts[0], acodec: parts[1] };
    return {};
  }

  function request(url, options) {
    options = options || {};
    var method = options.method || "GET";
    var headers = Object.assign(
      {
        "Accept-Charset": "ISO-8859-1,utf-8;q=0.7,*;q=0.7",
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Encoding": "gzip, deflate",
        "User-Agent":
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/75.0.3770.14 Safari/537.36",
      },
      options.extraHeaders || {}
    );
    var contentType = headers["content-type"];
    var payload = "";
    if (method === "POST" && options.body != null) {
      if (contentType === "application/x-www-form-urlencoded" && typeof options.body === "object") {
        payload = Object.keys(options.body)
          .map(function (key) {
            return encodeURIComponent(key) + "=" + encodeURIComponent(options.body[key]);
          })
          .join("&");
      } else if (typeof options.body === "string") {
        payload = options.body;
      } else {
        payload = JSON.stringify(options.body);
      }
    }
    return new Promise(function (resolve) {
      var done = function (success, result, errCode, errMsg) {
        resolve({
          success: !!success,
          result: result == null ? "" : String(result),
          errCode: errCode || 0,
          errMsg: errMsg || "",
        });
      };
      if (vsplayer.requestMethodHeadersBodyThen) {
        vsplayer.requestMethodHeadersBodyThen(url, method, headers, payload, done);
      } else {
        vsplayer.requestMethodHeadersBodyOptionsThen(
          url,
          method,
          headers,
          payload,
          { cache: !!options.cache, withoutCookie: !!options.withoutCookie },
          done
        );
      }
    });
  }

  function parseForObjectFromStartpoint(text, start) {
    var source = text.substr(start);
    if (source[0] !== "{") throw new Error("Invalid start point");
    var stack = ["{"];
    var close = { "{": "}", "[": "]", '"': '"' };
    var i = 1;
    while (i < source.length && stack.length) {
      var ch = source[i];
      var top = stack[stack.length - 1];
      if (ch !== close[top]) {
        if (top === '"') {
          if (ch === "\\") {
            i += 2;
            continue;
          }
        } else if (ch in close) {
          stack.push(ch);
        }
        i += 1;
      } else {
        stack.pop();
        i += 1;
      }
    }
    return source.substr(0, i);
  }

  function parseYtcfg(content) {
    var ytcfg = {
      data_: {},
      d: function () {
        return ytcfg.data_ || (ytcfg.data_ = {});
      },
      get: function (key, fallback) {
        return key in ytcfg.d() ? ytcfg.d()[key] : fallback;
      },
      set: function () {
        if (arguments.length > 1) ytcfg.d()[arguments[0]] = arguments[1];
        else {
          for (var key in arguments[0]) ytcfg.d()[key] = arguments[0][key];
        }
      },
    };
    var calls = [];
    var needle = "ytcfg.set(";
    var from = 0;
    while (from < content.length) {
      var at = content.indexOf(needle, from);
      if (at < 0) break;
      var start = at + needle.length;
      from = start + 1;
      if (content[start] !== "{") continue;
      try {
        calls.push("ytcfg.set(" + parseForObjectFromStartpoint(content, start) + ");");
      } catch (e) {}
    }
    if (!calls.length) throw new Error("could not find ytcList");
    for (var i = 0; i < calls.length; i++) {
      try {
        eval(calls[i]);
      } catch (e) {}
    }
    return { ytcfg: ytcfg };
  }

  function playerResponseFromPage(html) {
    var re = /ytInitialPlayerResponse\s*=\s*/g;
    var match;
    while ((match = re.exec(html))) {
      var start = match.index + match[0].length;
      if (html[start] !== "{") continue;
      try {
        return JSON.parse(parseForObjectFromStartpoint(html, start));
      } catch (e) {}
    }
    return null;
  }

  function playerJsUrlFromPage(html) {
    var match = /\/s\/player\\?\/([a-zA-Z0-9]{8})\\?\//.exec(html);
    return match
      ? "https://www.youtube.com/s/player/" + match[1] + "/player_ias.vflset/en_US/base.js"
      : "";
  }

  function checkDataWithVideoId(data, videoID) {
    if (!data) return false;
    try {
      var videoData = JSON.parse(data);
      var playerResponse = videoData.playerResponse || videoData;
      return playerResponse && playerResponse.videoDetails && playerResponse.videoDetails.videoId === videoID;
    } catch (e) {}
    return false;
  }

  var api = {
    visitorData: "",
    fileURL: "",
    sts: "",
    cipher: null,
    initPromise: null,
  };

  function clientUserAgent(clientKey) {
    return CLIENTS[clientKey].INNERTUBE_CONTEXT.client.userAgent || DESKTOP_UA;
  }

  function buildClientHeaders(clientKey) {
    var client = CLIENTS[clientKey];
    var headers = {};
    if (client.INNERTUBE_CONTEXT_CLIENT_NAME) {
      headers["X-YouTube-Client-Name"] = client.INNERTUBE_CONTEXT_CLIENT_NAME;
      headers["X-YouTube-Client-Version"] = client.INNERTUBE_CONTEXT.client.clientVersion;
    }
    return headers;
  }

  function isEmbeddedClient(clientKey) {
    var name = CLIENTS[clientKey].INNERTUBE_CONTEXT.client.clientName || "";
    return name.indexOf("EMBEDDED") !== -1;
  }

  function buildRequestUrl(clientKey) {
    var client = CLIENTS[clientKey];
    return "https://" + client.INNERTUBE_HOST + "/youtubei/v1/player?key=" + client.INNERTUBE_API_KEY;
  }

  function buildHtmlPageUrl(clientKey, id) {
    return (
      "https://" +
      CLIENTS[clientKey].INNERTUBE_HOST +
      "/watch?v=" +
      id +
      "&has_verified=1&bpctr=9999999999"
    );
  }

  function playerBody(id, clientKey, userInfo, signatureTimestamp, embeddedConfig) {
    var lang = "en";
    if (userInfo && (userInfo.uLangu || userInfo.lang)) {
      lang = String(userInfo.uLangu || userInfo.lang).split("-")[0] || lang;
    }
    var base = CLIENTS[clientKey].INNERTUBE_CONTEXT;
    var context = Object.assign({}, base);
    if (embeddedConfig && embeddedConfig.context) {
      context = Object.assign({}, embeddedConfig.context);
      context.client = Object.assign({}, context.client, { hl: lang });
      context.adSignalsInfo = context.adSignalsInfo || {};
      if (base.thirdParty && base.thirdParty.embedUrl) {
        context.thirdParty = Object.assign({}, context.thirdParty, {
          embedUrl: base.thirdParty.embedUrl,
        });
      }
    } else {
      context.client = Object.assign({}, context.client, { hl: lang });
    }
    var body = {
      context: context,
      videoId: id,
      playbackContext: {
        contentPlaybackContext: Object.assign(
          { html5Preference: "HTML5_PREF_WANTS" },
          signatureTimestamp ? { signatureTimestamp: signatureTimestamp } : {},
          embeddedConfig && embeddedConfig.encryptedHostFlags
            ? { encryptedHostFlags: embeddedConfig.encryptedHostFlags }
            : {}
        ),
      },
      contentCheckOk: true,
      racyCheckOk: true,
    };
    return body;
  }

  function getVisitorData() {
    return request("https://www.youtube.com", {
      method: "GET",
      extraHeaders: {
        "User-Agent":
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/75.0.3770.14 Safari/537.36",
      },
    }).then(function (res) {
      if (!res.success) return "";
      try {
        return parseYtcfg(res.result).ytcfg.get("VISITOR_DATA", "") || "";
      } catch (e) {
        var match = res.result.match(/"VISITOR_DATA":"([^"]+)"/);
        return match ? match[1] : "";
      }
    }).catch(function () { return ""; });
  }

  function getPlayerVersion() {
    return request("https://www.youtube.com/iframe_api", { method: "GET" }).then(function (res) {
      if (!res.success || !res.result) return "";
      var match = res.result.match(/player\\?\/([a-zA-Z0-9]{8})\\?/);
      return match && match[1] ? match[1] : "";
    }).catch(function () { return ""; });
  }

  function getSignatureTimestamp() {
    if (api.fileURL && api.sts) return Promise.resolve(api.sts);
    return getPlayerVersion().then(function (playerVersion) {
      if (!playerVersion) return "";
      api.fileURL =
        "https://www.youtube.com/s/player/" +
        playerVersion +
        "/player_ias.vflset/en_US/base.js";
      return request(api.fileURL, { method: "GET" }).then(function (res) {
        if (!res.success || !res.result) return "";
        var match = res.result.match(/signatureTimestamp[=:](\d+)/);
        if (match && match[1]) {
          api.sts = match[1];
          api.playerSource = res.result;
          return match[1];
        }
        return "";
      });
    }).catch(function () { return ""; });
  }

  function getEmbeddedConfig(clientKey, id) {
    var embedUrl = (CLIENTS[clientKey].INNERTUBE_CONTEXT.thirdParty || {}).embedUrl || "";
    return request("https://www.youtube.com/embed/" + id + "?html5=1", {
      method: "GET",
      extraHeaders: Object.assign({ "User-Agent": DESKTOP_UA }, embedUrl ? { Referer: embedUrl } : {}),
    }).then(function (res) {
      if (!res.success) return null;
      var context = null;
      var encryptedHostFlags = "";
      try {
        var ytcfg = parseYtcfg(res.result).ytcfg;
        context = ytcfg.get("INNERTUBE_CONTEXT", null);
        encryptedHostFlags =
          (ytcfg.get("WEB_PLAYER_CONTEXT_CONFIGS", {}).WEB_PLAYER_CONTEXT_CONFIG_ID_EMBEDDED_PLAYER || {})
            .encryptedHostFlags || "";
      } catch (e) {}
      if (!encryptedHostFlags && context) {
        try {
          encryptedHostFlags = context.thirdParty.embeddedPlayerContext.embeddedPlayerEncryptedContext || "";
        } catch (e) {}
      }
      return context || encryptedHostFlags
        ? { context: context, encryptedHostFlags: encryptedHostFlags }
        : null;
    }).catch(function () { return null; });
  }

  function fetchHtmlPagePlayerResponse(clientKey, id) {
    return request(buildHtmlPageUrl(clientKey, id), {
      method: "GET",
      extraHeaders: { "User-Agent": clientUserAgent(clientKey) },
    }).then(function (res) {
      if (!res.success) return res;
      var playerResponse = playerResponseFromPage(res.result);
      if (!playerResponse) {
        return {
          success: false,
          result: "",
          errCode: 100,
          errMsg: "html page: ytInitialPlayerResponse not found",
        };
      }
      return {
        success: true,
        result: JSON.stringify(playerResponse),
        errCode: res.errCode,
        errMsg: "",
        jsUrl: playerJsUrlFromPage(res.result),
      };
    });
  }

  function fetchPlayer(clientKey, id, userInfo, signatureTimestamp, embeddedConfig, visitorData) {
    var headers = buildClientHeaders(clientKey);
    if (visitorData) headers["X-Goog-Visitor-Id"] = visitorData;
    return request(buildRequestUrl(clientKey), {
      method: "POST",
      extraHeaders: Object.assign({}, headers, {
        Origin: "https://" + CLIENTS[clientKey].INNERTUBE_HOST,
        "content-type": "application/json",
        "User-Agent": clientUserAgent(clientKey),
      }),
      body: playerBody(id, clientKey, userInfo, signatureTimestamp, embeddedConfig),
    });
  }

  function analyzePlayUrl(urlList, fileUrl) {
    if (!urlList || !urlList.length || !fileUrl) return Promise.resolve([]);
    return request("https://api.offline-player.com/v1/video/bsd2?jsUrl=" + encodeURIComponent(fileUrl), {
      method: "POST",
      extraHeaders: { "content-type": "application/json" },
      body: urlList,
    }).then(function (res) {
      if (!res.success || !res.result) return [];
      try {
        var data = JSON.parse(res.result);
        return Array.isArray(data) ? data : [];
      } catch (e) {
        return [];
      }
    }).catch(function () { return []; });
  }

  function playabilityError(playerResponse) {
    var status = (playerResponse && playerResponse.playabilityStatus) || {};
    if (status.status === "ERROR") throw new Error("is unavailable");
    if (status.status === "LOGIN_REQUIRED") throw new Error("login required");
    if (status.status === "UNPLAYABLE") throw new Error("unplayable");
  }

  async function handleInfo(playerResponse, jsUrl) {
    playabilityError(playerResponse);
    var details = playerResponse.videoDetails || {};
    var micro = (playerResponse.microformat && playerResponse.microformat.playerMicroformatRenderer) || {};
    var streaming = playerResponse.streamingData || {};
    var formats = (streaming.formats || []).concat(streaming.adaptiveFormats || []);
    var out = [];
    if (details.isLive) {
      if (streaming.hlsManifestUrl) out.push({ url: streaming.hlsManifestUrl });
    } else {
      var encrypted = formats
        .map(function (item) {
          return item.signatureCipher || item.cipher || (item.url && item.url.indexOf("&n=") >= 0 ? item.url : false);
        })
        .filter(Boolean);
      var deciphered = [];
      if (encrypted.length) deciphered = await analyzePlayUrl(encrypted, jsUrl || api.fileURL || "");
      for (var i = 0; i < formats.length; i++) {
        var item = formats[i];
        if (item.targetDurationSec || item.drmFamilies || item.type === "FORMAT_STREAM_TYPE_OTF") continue;
        var url = item.url;
        if (deciphered.length) {
          var token = item.signatureCipher || item.cipher || item.url;
          for (var j = 0; j < deciphered.length; j++) {
            var row = deciphered[j];
            if (
              row &&
              decodeURIComponent(token || "") === decodeURIComponent(row.signEncrypted || "")
            ) {
              url = row.signDecrypted;
            }
          }
        }
        if (!url) continue;
        var bitrate = item.averageBitrate || item.bitrate;
        var format = {
          filesize: item.contentLength,
          width: item.width,
          height: item.height,
          type: item.mimeType,
          quality: item.quality,
          itag: item.itag,
          fps: item.fps,
          bitrate: bitrate,
          url: url,
        };
        if (item.mimeType) {
          try {
            var mime = item.mimeType.match(/((?:[^\/]+)\/(?:[^;]+))(?:;\s*codecs="([^"]+)")?/);
            format.ext = mimetype2ext(mime[1]);
            Object.assign(format, parseCodecs(mime[2]));
          } catch (e) {}
        }
        if (format.ext) format.container = format.ext + "_dash";
        out.push(format);
      }
    }
    if (!out.length) {
      if (streaming.licenseInfos) throw new Error("This video is DRM protected");
      var screen = (playerResponse.playabilityStatus && playerResponse.playabilityStatus.errorScreen) || {};
      var renderer = screen.playerErrorMessageRenderer || {};
      var reason = getText(renderer.reason) || (playerResponse.playabilityStatus && playerResponse.playabilityStatus.reason) || "";
      var subreason = getText(renderer.subreason);
      if (subreason) reason = reason ? reason + "," + subreason : subreason;
      throw new Error(reason || "formats list is empty");
    }
    if (!out[0].url) throw new Error("the URL cannot be found in the first format");
    var thumbs = [];
    var sources = [details, micro];
    for (var s = 0; s < sources.length; s++) {
      var list = (sources[s].thumbnail && sources[s].thumbnail.thumbnails) || [];
      for (var t = 0; t < list.length; t++) {
        if (list[t] && list[t].url) thumbs.push(list[t]);
      }
      if (thumbs.length) break;
    }
    var channelID = details.channelId || micro.externalChannelId || "";
    return {
      isLive: !!details.isLive,
      title: details.title || getText(micro.title),
      formats: out,
      thumbnails: thumbs,
      description: details.shortDescription || "",
      category: micro.category || [],
      duration: details.lengthSeconds || micro.lengthSeconds || 0,
      viewCount: details.viewCount || micro.viewCount,
      keywords: [],
      averageRating: details.averageRating,
      uploader: details.author || "",
      channelID: channelID,
      channelURL: channelID ? "https://www.youtube.com/channel/" + channelID : "",
      recommendInfo: [],
      avatar: [],
      videoId: details.videoId || "",
    };
  }

  async function queryVideoInfo(url, userInfo) {
    var types = ["web_embedded", "youtubeweb_html_mobile"];
    var id = videoIdFromURL(url);
    var visitor = api.visitorData || (await getVisitorData());
    if (visitor) api.visitorData = visitor;
    var signatureTimestamp = "";
    if (CLIENTS[types[0]].REQUIRE_JS_PLAYER) signatureTimestamp = await getSignatureTimestamp();
    var chosen = null;
    for (var index = 0; index < types.length; index++) {
      var clientKey = types[index];
      var embeddedConfig = null;
      if (isEmbeddedClient(clientKey)) embeddedConfig = await getEmbeddedConfig(clientKey, id);
      if (index > 0 && CLIENTS[clientKey].REQUIRE_JS_PLAYER && !signatureTimestamp) {
        signatureTimestamp = await getSignatureTimestamp();
      }
      var result = CLIENTS[clientKey].IS_HTML_PAGE
        ? await fetchHtmlPagePlayerResponse(clientKey, id)
        : await fetchPlayer(clientKey, id, userInfo, signatureTimestamp, embeddedConfig, visitor);
      if (result && result.success && checkDataWithVideoId(result.result, id)) {
        chosen = result;
        break;
      }
      chosen = result;
    }
    if (!chosen || !chosen.success || !checkDataWithVideoId(chosen.result, id)) {
      throw new Error((chosen && chosen.errMsg) || "extract failed");
    }
    var parsed = JSON.parse(chosen.result);
    var playerResponse = parsed.playerResponse || parsed;
    var info = await handleInfo(playerResponse, chosen.jsUrl || "");
    info.id = id;
    info.webURL = url;
    return info;
  }

  function queryUserInfo() {
    return new Promise(function (resolve) {
      try {
        vsplayer.queryUserInfo(function (info) {
          if (typeof info === "string") {
            try { info = JSON.parse(info); } catch (e) { info = {}; }
          }
          resolve(info || {});
        });
      } catch (e) {
        resolve({});
      }
    });
  }

  function send(envelope) {
    if (vsplayer && vsplayer.sendMessageToNative) vsplayer.sendMessageToNative(envelope);
  }

  function postMessageToJSBridge(messageJson) {
    var envelope;
    try {
      envelope = JSON.parse(messageJson);
    } catch (e) {
      return;
    }
    if (!envelope || envelope.event !== 0) {
      send(Object.assign({}, envelope, {
        data: { success: false, errorMsg: "unsupported", data: { url: "" } },
      }));
      return;
    }
    var rawURL = envelope.data && envelope.data.url;
    var watch = rawURL;
    try {
      var id = videoIdFromURL(rawURL);
      var host = String(rawURL).indexOf("music.youtube.com") >= 0 ? "music" : "www";
      watch = "https://" + host + ".youtube.com/watch?v=" + id;
    } catch (e) {
      send(Object.assign({}, envelope, {
        data: { success: false, errorMsg: "url is invaild", data: { url: rawURL || "" } },
      }));
      return;
    }
    queryUserInfo()
      .then(function (info) { return queryVideoInfo(watch, info); })
      .then(function (music) {
        send(Object.assign({}, envelope, {
          data: {
            success: true,
            errorMsg: "",
            data: { music: music, library: null, url: watch },
          },
        }));
      })
      .catch(function (error) {
        send(Object.assign({}, envelope, {
          data: {
            success: true,
            errorMsg: (error && error.message) || "unknow mistake",
            data: { music: null, library: null, url: watch },
          },
        }));
      });
  }

  exports.postMessageToJSBridge = postMessageToJSBridge;
  // The published bridge-ios.html waits on window.resolver. The in-app page
  // waits on window.extractor. Both names must point at this same object.
  var globalRoot = typeof window !== "undefined" ? window : typeof self !== "undefined" ? self : this;
  globalRoot.extractor = exports;
  globalRoot.resolver = exports;
})(typeof window !== "undefined" ? (window.extractor = window.extractor || {}) : {});
