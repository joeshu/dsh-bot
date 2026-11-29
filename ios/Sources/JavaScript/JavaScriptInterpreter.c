#include "JavaScriptInterpreter.h"
#include "quickjs.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#endif

enum { max_output = 16384 };

typedef struct {
    uint64_t deadline;
    char logs[max_output + 1];
    size_t length;
} Evaluation;

static uint64_t milliseconds(void) {
    struct timespec now = {0};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

static int should_interrupt(JSContext *context, void *opaque) {
    (void)context;
    return milliseconds() >= ((Evaluation *)opaque)->deadline;
}

static void append_log(Evaluation *evaluation, const char *text, size_t length) {
    const size_t remaining = max_output - evaluation->length;
    if (length > remaining) {
        length = remaining;
        while (length && ((unsigned char)text[length] & 0xc0) == 0x80) --length;
    }
    memcpy(evaluation->logs + evaluation->length, text, length);
    evaluation->length += length;
}

static JSValue log_message(JSContext *context, JSValueConst receiver, int argc, JSValueConst *argv) {
    (void)receiver;
    Evaluation *evaluation = JS_GetContextOpaque(context);
    for (int index = 0; index < argc && evaluation->length < max_output; ++index) {
        size_t length;
        const char *text = JS_ToCStringLen(context, &length, argv[index]);
        if (!text) return JS_EXCEPTION;
        if (index != 0) append_log(evaluation, " ", 1);
        append_log(evaluation, text, length);
        JS_FreeCString(context, text);
    }
    append_log(evaluation, "\n", 1);
    return JS_UNDEFINED;
}

static JSValue native_random_bytes(JSContext *context, JSValueConst receiver, int argc, JSValueConst *argv) {
    (void)receiver;
    if (argc < 1) return JS_ThrowTypeError(context, "Expected TypedArray");
    size_t offset = 0, byte_length = 0, bytes_per_element = 0;
    JSValue ab = JS_GetTypedArrayBuffer(context, argv[0], &offset, &byte_length, &bytes_per_element);
    if (JS_IsException(ab)) return ab;
    if (byte_length > 65536) {
        JS_FreeValue(context, ab);
        return JS_ThrowRangeError(context, "getRandomValues length exceeds 65536 bytes");
    }
    size_t ab_size = 0;
    uint8_t *buf = JS_GetArrayBuffer(context, &ab_size, ab);
    if (!buf || offset + byte_length > ab_size) {
        JS_FreeValue(context, ab);
        return JS_ThrowTypeError(context, "Invalid ArrayBuffer");
    }
#if defined(__APPLE__)
    arc4random_buf(buf + offset, byte_length);
#else
    for (size_t i = 0; i < byte_length; ++i) buf[offset + i] = (uint8_t)(rand() & 0xff);
#endif
    JS_FreeValue(context, ab);
    return JS_DupValue(context, argv[0]);
}

#if defined(__APPLE__)
static JSValue native_sha256_bytes(JSContext *context, JSValueConst receiver, int argc, JSValueConst *argv) {
    (void)receiver;
    if (argc < 1) return JS_ThrowTypeError(context, "Expected Uint8Array or ArrayBuffer");
    size_t offset = 0, byte_length = 0, bpe = 0;
    uint8_t *src = NULL;
    JSValue ab = JS_GetTypedArrayBuffer(context, argv[0], &offset, &byte_length, &bpe);
    if (!JS_IsException(ab)) {
        size_t ab_size = 0;
        uint8_t *buf = JS_GetArrayBuffer(context, &ab_size, ab);
        if (buf && offset + byte_length <= ab_size) src = buf + offset;
    } else {
        JSValue ignored = JS_GetException(context);
        JS_FreeValue(context, ignored);
        src = JS_GetArrayBuffer(context, &byte_length, argv[0]);
        ab = JS_UNDEFINED;
    }
    if (!src && byte_length > 0) {
        if (!JS_IsUndefined(ab)) JS_FreeValue(context, ab);
        return JS_ThrowTypeError(context, "Expected ArrayBuffer or TypedArray");
    }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(src ? src : (const uint8_t *)"", (CC_LONG)byte_length, digest);
    if (!JS_IsUndefined(ab)) JS_FreeValue(context, ab);
    return JS_NewArrayBufferCopy(context, digest, sizeof(digest));
}
#endif

static const char *SANDBOX_WEB_POLYFILL =
    "(function(g){\n"
    "  const B64='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';\n"
    "  if(typeof g.btoa!=='function'){\n"
    "    g.btoa=function(s){s=String(s);let o='';for(let i=0;i<s.length;i+=3){\n"
    "      const a=s.charCodeAt(i),b=i+1<s.length?s.charCodeAt(i+1):NaN,c=i+2<s.length?s.charCodeAt(i+2):NaN;\n"
    "      if(a>255||b>255||c>255)throw new RangeError('btoa expects Latin1');\n"
    "      o+=B64[a>>2]+B64[((a&3)<<4)|(isNaN(b)?0:b>>4)]+(isNaN(b)?'=':B64[((b&15)<<2)|(isNaN(c)?0:c>>6)])+(isNaN(c)?'=':B64[c&63]);\n"
    "    }return o;};\n"
    "  }\n"
    "  if(typeof g.TextEncoder!=='function'){\n"
    "    g.TextEncoder=class TextEncoder{\n"
    "      get encoding(){return 'utf-8';}\n"
    "      encode(str=''){\n"
    "        const s=String(str),out=[];\n"
    "        for(let i=0;i<s.length;i++){\n"
    "          let cp=s.codePointAt(i); if(cp>0xffff)i++;\n"
    "          if(cp<0x80)out.push(cp);\n"
    "          else if(cp<0x800)out.push(0xc0|(cp>>6),0x80|(cp&0x3f));\n"
    "          else if(cp<0x10000)out.push(0xe0|(cp>>12),0x80|((cp>>6)&0x3f),0x80|(cp&0x3f));\n"
    "          else out.push(0xf0|(cp>>18),0x80|((cp>>12)&0x3f),0x80|((cp>>6)&0x3f),0x80|(cp&0x3f));\n"
    "        }\n"
    "        return new Uint8Array(out);\n"
    "      }\n"
    "    };\n"
    "  }\n"
    "  if(typeof g.TextDecoder!=='function'){\n"
    "    g.TextDecoder=class TextDecoder{\n"
    "      constructor(enc='utf-8'){this.encoding=String(enc).toLowerCase();}\n"
    "      decode(input){\n"
    "        if(!input)return '';\n"
    "        const b=input instanceof Uint8Array?input:ArrayBuffer.isView(input)?new Uint8Array(input.buffer,input.byteOffset,input.byteLength):new Uint8Array(input);\n"
    "        let s='';\n"
    "        for(let i=0;i<b.length;){\n"
    "          const c=b[i++];\n"
    "          if(c<0x80){s+=String.fromCharCode(c);continue;}\n"
    "          if((c&0xe0)===0xc0&&i<b.length){s+=String.fromCharCode(((c&0x1f)<<6)|(b[i++]&0x3f));continue;}\n"
    "          if((c&0xf0)===0xe0&&i+1<b.length){s+=String.fromCharCode(((c&0x0f)<<12)|((b[i++]&0x3f)<<6)|(b[i++]&0x3f));continue;}\n"
    "          if((c&0xf8)===0xf0&&i+2<b.length){const cp=((c&0x07)<<18)|((b[i++]&0x3f)<<12)|((b[i++]&0x3f)<<6)|(b[i++]&0x3f);s+=String.fromCodePoint(cp);continue;}\n"
    "          s+='\\ufffd';\n"
    "        }\n"
    "        return s;\n"
    "      }\n"
    "    };\n"
    "  }\n"
    "  if(typeof g.structuredClone!=='function'){\n"
    "    g.structuredClone=function structuredClone(val,seen=new WeakMap()){\n"
    "      if(val===null||typeof val!=='object')return val;\n"
    "      if(seen.has(val))return seen.get(val);\n"
    "      if(val instanceof Date)return new Date(val.getTime());\n"
    "      if(val instanceof RegExp)return new RegExp(val.source,val.flags);\n"
    "      if(val instanceof ArrayBuffer)return val.slice(0);\n"
    "      if(ArrayBuffer.isView(val))return new val.constructor(val.buffer.slice(val.byteOffset,val.byteOffset+val.byteLength));\n"
    "      if(val instanceof Map){const m=new Map();seen.set(val,m);val.forEach((v,k)=>m.set(structuredClone(k,seen),structuredClone(v,seen)));return m;}\n"
    "      if(val instanceof Set){const s=new Set();seen.set(val,s);val.forEach(v=>s.add(structuredClone(v,seen)));return s;}\n"
    "      const out=Array.isArray(val)?[]:{};\n"
    "      seen.set(val,out);\n"
    "      for(const k of Object.keys(val))out[k]=structuredClone(val[k],seen);\n"
    "      return out;\n"
    "    };\n"
    "  }\n"
    "  if(g.__dsbotCrypto){\n"
    "    const native=g.__dsbotCrypto; delete g.__dsbotCrypto;\n"
    "    const hex=(u)=>Array.from(u,b=>b.toString(16).padStart(2,'0')).join('');\n"
    "    g.crypto={\n"
    "      getRandomValues:(arr)=>native.getRandomValues(arr),\n"
    "      randomUUID:()=>{const b=native.getRandomValues(new Uint8Array(16));b[6]=(b[6]&0x0f)|0x40;b[8]=(b[8]&0x3f)|0x80;const h=hex(b);return h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);},\n"
    "      sha256Hex:(input)=>{if(!native.sha256)throw new Error('SHA-256 unavailable');const bytes=typeof input==='string'?new g.TextEncoder().encode(input):input;return hex(new Uint8Array(native.sha256(bytes)));},\n"
    "      subtle:native.sha256?{digest:(alg,data)=>{const a=(typeof alg==='string'?alg:alg&&alg.name||'').toUpperCase();if(a!=='SHA-256')return Promise.reject(new Error('Only SHA-256 is supported in js_eval'));const bytes=typeof data==='string'?new g.TextEncoder().encode(data):data;return Promise.resolve(native.sha256(bytes));}}:undefined,\n"
    "    };\n"
    "  }\n"
    "})(globalThis);\n";

static char *copy_value(JSContext *context, JSValueConst value) {
    size_t length;
    const char *text = JS_ToCStringLen(context, &length, value);
    if (!text) return NULL;
    if (length > max_output) {
        length = max_output;
        while (length && ((unsigned char)text[length] & 0xc0) == 0x80) --length;
    }
    char *copy = malloc(length + 1);
    if (copy) {
        for (size_t i = 0; i < length; ++i) {
            copy[i] = text[i] == '\0' ? ' ' : text[i];
        }
        copy[length] = '\0';
    }
    JS_FreeCString(context, text);
    return copy;
}

DSBotJavaScriptResult dsbot_evaluate_javascript(const char *script, size_t length, int timeout_ms) {
    DSBotJavaScriptResult result = {0};
    if (length > 262144 || timeout_ms <= 0) {
        result.error = strdup("脚本超过执行限制。");
        return result;
    }
    JSRuntime *runtime = JS_NewRuntime();
    if (!runtime) {
        result.error = strdup("无法初始化 JavaScript。");
        return result;
    }
    JS_SetCanBlock(runtime, false);
    JS_SetMemoryLimit(runtime, 16 * 1024 * 1024);
    JS_SetMaxStackSize(runtime, 256 * 1024);
    JSContext *context = JS_NewContext(runtime);
    if (!context) {
        JS_FreeRuntime(runtime);
        result.error = strdup("无法创建 JavaScript 上下文。");
        return result;
    }
    Evaluation evaluation = { .deadline = milliseconds() + (uint64_t)timeout_ms };
    JS_SetContextOpaque(context, &evaluation);
    JS_SetInterruptHandler(runtime, should_interrupt, &evaluation);

    JSValue global = JS_GetGlobalObject(context);
    JSValue console = JS_NewObject(context);
    JS_SetPropertyStr(context, console, "log", JS_NewCFunction(context, log_message, "log", 1));
    JS_SetPropertyStr(context, console, "warn", JS_NewCFunction(context, log_message, "warn", 1));
    JS_SetPropertyStr(context, console, "error", JS_NewCFunction(context, log_message, "error", 1));
    JS_SetPropertyStr(context, global, "console", console);

    JSValue crypto_bridge = JS_NewObject(context);
    JS_SetPropertyStr(context, crypto_bridge, "getRandomValues", JS_NewCFunction(context, native_random_bytes, "getRandomValues", 1));
#if defined(__APPLE__)
    JS_SetPropertyStr(context, crypto_bridge, "sha256", JS_NewCFunction(context, native_sha256_bytes, "sha256", 1));
#endif
    JS_SetPropertyStr(context, global, "__dsbotCrypto", crypto_bridge);
    JS_FreeValue(context, global);

    JSValue bootstrap = JS_Eval(context, SANDBOX_WEB_POLYFILL, strlen(SANDBOX_WEB_POLYFILL), "<sandbox-polyfill>", JS_EVAL_TYPE_GLOBAL);
    JS_FreeValue(context, bootstrap);

    JSValue value = JS_Eval(context, script, length, "script.js", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsObject(value)) {
        JSValue rendered = JS_JSONStringify(context, value, JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(rendered)) {
            JSValue ignored = JS_GetException(context);
            JS_FreeValue(context, ignored);
            JS_FreeValue(context, rendered);
        } else {
            JS_FreeValue(context, value);
            value = rendered;
        }
    }
    if (JS_IsException(value)) {
        JSValue error = JS_GetException(context);
        result.error = milliseconds() >= evaluation.deadline ? strdup("JavaScript 执行超时。") : copy_value(context, error);
        if (!result.error) result.error = strdup("JavaScript 执行失败。");
        JS_FreeValue(context, error);
    } else if (!JS_IsUndefined(value) && !JS_IsNull(value)) {
        result.value = copy_value(context, value);
        if (!result.value) result.error = strdup("JavaScript 结果无法转换。");
    }
    JS_FreeValue(context, value);
    for (size_t i = 0; i < evaluation.length; ++i) {
        if (evaluation.logs[i] == '\0') evaluation.logs[i] = ' ';
    }
    result.logs = strdup(evaluation.logs);
    JS_FreeContext(context);
    JS_FreeRuntime(runtime);
    return result;
}

void dsbot_free_javascript_result(DSBotJavaScriptResult result) {
    free(result.value);
    free(result.logs);
    free(result.error);
}
