-- Build yyjson (0.12.0) into a shared library next to this module, plus a
-- small bridge (shim.c) that exports the mutable-editing functions which are
-- `static inline` in yyjson.h and therefore not present in a plain .so build.

local build = require("lde-build")

local isWindows = jit.os == "Windows"
local isMac     = jit.os == "OSX"
local libName   = isWindows and "libyyjson.dll" or (isMac and "libyyjson.dylib" or "libyyjson.so")

local srcDir   = "yyjson"
local tarball  = "yyjson-0.12.0.tar.gz"
local yyjsonC  = srcDir .. "/src/yyjson.c"

-- Fetch and extract yyjson once. Idempotent: if the source is already present
-- (from a previous build) nothing is downloaded. Stale leftovers from older
-- builds (e.g. an unpacked `yyjson-0.12.0` directory) are removed first so a
-- rebuild never trips over them.
if not build:exists(yyjsonC) then
	if isWindows then
		build:sh('if exist "yyjson-0.12.0" rmdir /s /q "yyjson-0.12.0"')
		build:sh('if exist "' .. srcDir .. '" rmdir /s /q "' .. srcDir .. '"')
	else
		build:sh("rm -rf yyjson-0.12.0 " .. srcDir)
	end
	local content = build:fetch("https://github.com/ibireme/yyjson/archive/refs/tags/0.12.0.tar.gz")
	build:write(tarball, content)
	build:extract(tarball, ".")
	build:delete(tarball)
	build:move("yyjson-0.12.0", srcDir)
end

-- Bridge that exposes the inline mutable-value API to ffi (lookup, insert,
-- append, remove, upsert). All `yyjson_mut_*` helpers it calls are static
-- inline in yyjson.h, so they would otherwise be unavailable from Lua.
local shim = [==[
#include "yyjson.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* yyjson's mutable API is `static inline` in yyjson.h, so none of it is
   exported from a plain yyjson.c build. This shim is the boundary: everything
   the Lua side needs, with Lua-friendly shapes (NULL results, owner-returning
   mutators) so the ffi layer stays thin. */

/* ---- value construction ---- */

yyjson_mut_val *shim_mut_null(yyjson_mut_doc *doc) { return yyjson_mut_null(doc); }
yyjson_mut_val *shim_mut_bool(yyjson_mut_doc *doc, int value) { return yyjson_mut_bool(doc, value != 0); }
yyjson_mut_val *shim_mut_uint(yyjson_mut_doc *doc, uint64_t value) { return yyjson_mut_uint(doc, value); }
yyjson_mut_val *shim_mut_sint(yyjson_mut_doc *doc, int64_t value) { return yyjson_mut_sint(doc, value); }
yyjson_mut_val *shim_mut_real(yyjson_mut_doc *doc, double value) { return yyjson_mut_real(doc, value); }
yyjson_mut_val *shim_mut_array(yyjson_mut_doc *doc) { return yyjson_mut_arr(doc); }
yyjson_mut_val *shim_mut_object(yyjson_mut_doc *doc) { return yyjson_mut_obj(doc); }

yyjson_mut_val *shim_mut_string(yyjson_mut_doc *doc, const char *str, size_t len) {
    return yyjson_mut_strncpy(doc, str, len);
}

/* ---- arrays ---- */

yyjson_mut_val *shim_mut_arr_get(yyjson_mut_val *arr, size_t idx) {
    return yyjson_mut_arr_get(arr, idx);
}

int shim_mut_arr_append(yyjson_mut_val *arr, yyjson_mut_val *val) {
    return yyjson_mut_arr_append(arr, val);
}

int shim_mut_arr_insert(yyjson_mut_val *arr, yyjson_mut_val *val, size_t idx) {
    return yyjson_mut_arr_insert(arr, val, idx);
}

yyjson_mut_val *shim_mut_arr_remove(yyjson_mut_val *arr, size_t idx) {
    return yyjson_mut_arr_remove(arr, idx);
}

/* ---- objects (keys are copied into the document's string pool) ---- */

yyjson_mut_val *shim_mut_obj_get(yyjson_mut_val *obj, const char *key, size_t len) {
    return yyjson_mut_obj_getn(obj, key, len);
}

/* Upsert: yyjson_mut_obj_put replaces an existing key in place and appends a
   missing one, where yyjson_mut_obj_replace would silently do nothing. */
yyjson_mut_val *shim_mut_obj_set(yyjson_mut_doc *doc, yyjson_mut_val *obj,
                                 const char *key, size_t len, yyjson_mut_val *val) {
    yyjson_mut_val *k = yyjson_mut_strncpy(doc, key, len);
    yyjson_mut_obj_put(obj, k, val);
    return val;
}

/* Append a key/value pair, even when the key already exists. */
yyjson_mut_val *shim_mut_obj_add(yyjson_mut_doc *doc, yyjson_mut_val *obj,
                                 const char *key, size_t len, yyjson_mut_val *val) {
    yyjson_mut_val *k = yyjson_mut_strncpy(doc, key, len);
    yyjson_mut_obj_add(obj, k, val);
    return val;
}

yyjson_mut_val *shim_mut_obj_remove(yyjson_mut_val *obj, const char *key, size_t len) {
    return yyjson_mut_obj_remove_keyn(obj, key, len);
}

/* ---- object iteration ----
   Keys form a circular sibling list whose head is uni.ptr. The caller walks it
   by handing the last visited key back each time, so the cursor lives in Lua
   and this needs no iterator state: seed it with the head (NULL when empty),
   then ask for the value after that key. */

yyjson_mut_val *shim_mut_obj_iter_init(yyjson_mut_val *obj) {
    if (obj == NULL || !yyjson_mut_is_obj(obj) || unsafe_yyjson_get_len(obj) == 0) return NULL;
    return (yyjson_mut_val *)obj->uni.ptr;
}

yyjson_mut_val *shim_mut_obj_iter_next(yyjson_mut_val *key) {
    return key ? key->next : NULL;
}

yyjson_mut_val *shim_mut_obj_iter_next_key(yyjson_mut_val *key) {
    return key ? key->next->next : NULL;
}

/* ---- streams ----
   A file read a value at a time. The window holds the bytes from the read
   position on, and grows only for a value longer than it: what is in memory is
   one value's text and tree, not the file's. The Lua side walks the brackets,
   commas and colons between values with peek and skip. */

typedef struct shim_stream {
    FILE *file;
    char *text;
    size_t size;
    size_t at;
    size_t end;
} shim_stream;

shim_stream *shim_stream_open(const char *path, size_t window) {
    FILE *file = fopen(path, "rb");
    if (file == NULL) return NULL;
    /* The window is the buffer: stdio's own would be a second copy of it. */
    setvbuf(file, NULL, _IONBF, 0);
    shim_stream *stream = (shim_stream *)calloc(1, sizeof(shim_stream));
    char *text = (char *)malloc(window);
    if (stream == NULL || text == NULL) {
        free(stream);
        free(text);
        fclose(file);
        return NULL;
    }
    stream->file = file;
    stream->text = text;
    stream->size = window;
    return stream;
}

void shim_stream_close(shim_stream *stream) {
    fclose(stream->file);
    free(stream->text);
    free(stream);
}

/* Reads more of the file after what is unread. 0 at its end, or with no memory
   for a value longer than the window. */
static int stream_fill(shim_stream *stream) {
    if (stream->at > 0) {
        memmove(stream->text, stream->text + stream->at, stream->end - stream->at);
        stream->end -= stream->at;
        stream->at = 0;
    }
    if (stream->end == stream->size) {
        char *text = (char *)realloc(stream->text, stream->size * 2);
        if (text == NULL) return 0;
        stream->text = text;
        stream->size *= 2;
    }
    size_t got = fread(stream->text + stream->end, 1, stream->size - stream->end, stream->file);
    stream->end += got;
    return got > 0;
}

static int is_space(char c) { return c == ' ' || c == '\n' || c == '\r' || c == '\t'; }

/* The next byte that is not white space, left unread, or -1 at the end. */
int shim_stream_peek(shim_stream *stream) {
    for (;;) {
        while (stream->at < stream->end) {
            char c = stream->text[stream->at];
            if (!is_space(c)) return (unsigned char)c;
            stream->at++;
        }
        if (!stream_fill(stream)) return -1;
    }
}

void shim_stream_skip(shim_stream *stream) { stream->at++; }

/* Parses the value the stream is at and moves past it. Where it ends is found
   by its brackets and quotes alone; whether it is well formed is the parser's
   to say. */
yyjson_doc *shim_stream_value(shim_stream *stream, yyjson_read_flag flags, yyjson_read_err *err) {
    size_t length = 0;
    size_t depth = 0;
    int quoted = 0;
    int ended = 0;
    shim_stream_peek(stream);
    while (!ended) {
        if (stream->at + length >= stream->end) {
            if (stream_fill(stream)) continue;
            break;
        }
        char c = stream->text[stream->at + length];
        if (quoted) {
            if (c == '\\') {
                /* The escaped byte may be in the part of the file still to be read. */
                if (stream->at + length + 1 >= stream->end && !stream_fill(stream)) break;
                length += 2;
                continue;
            }
            length++;
            if (c == '"') {
                quoted = 0;
                ended = depth == 0;
            }
        } else if (c == '"') {
            quoted = 1;
            length++;
        } else if (c == '{' || c == '[') {
            depth++;
            length++;
        } else if (c == '}' || c == ']') {
            if (depth == 0) break;
            depth--;
            length++;
            ended = depth == 0;
        } else if (depth == 0 && (c == ',' || c == ':' || is_space(c))) {
            break;
        } else {
            length++;
        }
    }
    yyjson_doc *doc = yyjson_read_opts(stream->text + stream->at, length, flags, NULL, err);
    stream->at += length;
    return doc;
}
]==]
build:write(srcDir .. "/shim.c", shim)

-- Compile yyjson + shim into one shared library, in the build output dir.
-- (A plain cmake build would not include the shim, and its inline helpers are
-- exactly the editing API this package needs.)
local args = {
	"-O2",
	"-shared",
	"-I" .. srcDir .. "/src",
	srcDir .. "/src/yyjson.c",
	srcDir .. "/shim.c",
	"-o",
	libName,
}

if not isWindows then
	table.insert(args, 2, "-fPIC")
end

build:cc(args)

-- Strip only for a native build. `strip` on PATH is the host's and rejects a
-- cross-compiled object ("Unable to recognise the architecture"); build.target
-- is the target triple, jit.arch the host's.
local hostArch = jit.arch == "arm64" and "aarch64" or jit.arch == "x64" and "x86_64" or jit.arch
local targetArch = (build.target or ""):match("^([^-]+)")
if not isWindows and targetArch == hostArch then
	local stripFlags = isMac and "-x" or "--strip-unneeded"
	build:sh('strip ' .. stripFlags .. ' "' .. build.outDir .. '/' .. libName .. '"')
end
