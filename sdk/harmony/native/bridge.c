#ifdef NEWIM_NODE_HOST
#include <node_api.h>
#else
#include <napi/native_api.h>
#endif

#include <stdbool.h>
#include <stdlib.h>

#include "newim_native.h"
#include "../transport/transport.h"

static const napi_type_tag client_type = {
    .lower = UINT64_C(0xab099551afbced23),
    .upper = UINT64_C(0xa1f3e327ad06c18e),
};

static const napi_type_tag wss_type = {
    .lower = UINT64_C(0x70daccf96e892f63),
    .upper = UINT64_C(0x905733d8365aa41e),
};

static napi_value fail(napi_env env, int32_t status) {
    const char *code = "NEWIM_NATIVE_INTERNAL_FAILURE";
    switch (status) {
        case NEWIM_NATIVE_INVALID_INPUT:
            code = "NEWIM_NATIVE_INVALID_INPUT";
            break;
        case NEWIM_NATIVE_CLOSED:
            code = "NEWIM_NATIVE_CLOSED";
            break;
        case NEWIM_NATIVE_BUSY:
            code = "NEWIM_NATIVE_BUSY";
            break;
        case NEWIM_NATIVE_STORE_UNAVAILABLE:
            code = "NEWIM_NATIVE_STORE_UNAVAILABLE";
            break;
    }
    (void)napi_throw_error(env, code, "NewIM native operation failed");
    return NULL;
}

static bool arguments(napi_env env, napi_callback_info info,
                      size_t count, napi_value *args) {
    size_t actual = count;
    return napi_get_cb_info(env, info, &actual, args, NULL, NULL) == napi_ok &&
           actual == count;
}

static int32_t read_text(napi_env env, napi_value value, size_t limit,
                         uint8_t **bytes, size_t *len) {
    if (napi_get_value_string_utf8(env, value, NULL, 0, len) != napi_ok ||
        *len == 0 || *len > limit) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    *bytes = malloc(*len + 1);
    if (*bytes == NULL) {
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, (char *)*bytes, *len + 1, &copied) != napi_ok ||
        copied != *len) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    return NEWIM_NATIVE_OK;
}

static void *read_tagged(napi_env env, napi_value value, const napi_type_tag *type) {
    bool matches = false;
    void *client = NULL;
    if (napi_check_object_type_tag(env, value, type, &matches) != napi_ok ||
        !matches || napi_unwrap(env, value, &client) != napi_ok) {
        return NULL;
    }
    return client;
}

static newim_native_client *read_client(napi_env env, napi_value value) {
    return read_tagged(env, value, &client_type);
}

static void finalize_client(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    newim_native_client *client = data;
    if (*client != 0) {
        (void)newim_native_close(*client);
    }
    free(client);
}

static napi_value abi_version(napi_env env, napi_callback_info info) {
    (void)info;
    napi_value value;
    if (napi_create_uint32(env, newim_native_abi_version(), &value) != napi_ok) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    return value;
}

static napi_value open_client(napi_env env, napi_callback_info info) {
    napi_value args[2];
    if (!arguments(env, info, 2, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    uint8_t *root = NULL;
    uint8_t *account = NULL;
    size_t root_len = 0;
    size_t account_len = 0;
    int32_t status = read_text(env, args[0], 4096, &root, &root_len);
    if (status == NEWIM_NATIVE_OK) {
        status = read_text(env, args[1], 128, &account, &account_len);
    }
    newim_native_client handle = 0;
    if (status == NEWIM_NATIVE_OK) {
        status = newim_native_open(root, root_len, account, account_len, &handle);
    }
    free(root);
    free(account);
    if (status != NEWIM_NATIVE_OK) {
        return fail(env, status);
    }
    newim_native_client *client = malloc(sizeof(*client));
    if (client == NULL) {
        (void)newim_native_close(handle);
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    *client = handle;
    napi_value result;
    if (napi_create_object(env, &result) != napi_ok ||
        napi_type_tag_object(env, result, &client_type) != napi_ok ||
        napi_wrap(env, result, client, finalize_client, NULL, NULL) != napi_ok) {
        finalize_client(env, client, NULL);
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    return result;
}

static napi_value submit_event(napi_env env, napi_callback_info info) {
    napi_value args[2];
    if (!arguments(env, info, 2, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_native_client *client = read_client(env, args[0]);
    if (client == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    uint8_t *event = NULL;
    size_t size = 0;
    int32_t status = read_text(env, args[1], NEWIM_NATIVE_MAX_EVENT_BYTES, &event, &size);
    if (status == NEWIM_NATIVE_OK) {
        status = newim_native_submit(*client, event, size);
    }
    free(event);
    if (status != NEWIM_NATIVE_OK) {
        return fail(env, status);
    }
    napi_value result;
    return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
}

static napi_value next_event(napi_env env, napi_callback_info info) {
    napi_value args[1];
    if (!arguments(env, info, 1, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_native_client *client = read_client(env, args[0]);
    if (client == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    size_t size = 0;
    int32_t status = newim_native_next(*client, NULL, 0, &size);
    napi_value result;
    if (status == NEWIM_NATIVE_NO_EVENT) {
        return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
    }
    if (status != NEWIM_NATIVE_BUFFER_TOO_SMALL) {
        return fail(env, status);
    }
    if (size == 0 || size > NEWIM_NATIVE_MAX_EVENT_BYTES) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    uint8_t *event = malloc(size);
    if (event == NULL) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    status = newim_native_next(*client, event, size, &size);
    napi_status mapped = napi_ok;
    if (status == NEWIM_NATIVE_OK) {
        mapped = napi_create_string_utf8(env, (char *)event, size, &result);
    }
    free(event);
    if (status != NEWIM_NATIVE_OK) {
        return fail(env, status);
    }
    return mapped == napi_ok ? result : fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
}

static napi_value close_client(napi_env env, napi_callback_info info) {
    napi_value args[1];
    if (!arguments(env, info, 1, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_native_client *client = read_client(env, args[0]);
    if (client == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    if (*client != 0) {
        int32_t status = newim_native_close(*client);
        if (status != NEWIM_NATIVE_OK) {
            return fail(env, status);
        }
        *client = 0;
    }
    napi_value result;
    return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
}

static void finalize_wss(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    newim_harmony_wss **wss = data;
    if (*wss != NULL) {
        (void)newim_harmony_wss_close(*wss);
    }
    free(wss);
}

static napi_value open_wss(napi_env env, napi_callback_info info) {
    napi_value args[3];
    if (!arguments(env, info, 3, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    const size_t limits[] = {1024, 4096, 512 * 1024};
    uint8_t *inputs[3] = {NULL};
    size_t sizes[3] = {0};
    int32_t status = NEWIM_NATIVE_OK;
    for (size_t i = 0; i < 3 && status == NEWIM_NATIVE_OK; ++i) {
        status = read_text(env, args[i], limits[i], &inputs[i], &sizes[i]);
    }
    newim_harmony_wss *wss = NULL;
    if (status == NEWIM_NATIVE_OK) {
        status = newim_harmony_wss_open(inputs[0], sizes[0], inputs[1], sizes[1],
                                       inputs[2], sizes[2], &wss);
    }
    if (inputs[1] != NULL) {
        volatile uint8_t *bearer = inputs[1];
        for (size_t i = 0; i < sizes[1]; ++i) {
            bearer[i] = 0;
        }
    }
    for (size_t i = 0; i < 3; ++i) {
        free(inputs[i]);
    }
    if (status != NEWIM_NATIVE_OK) {
        return fail(env, status);
    }
    newim_harmony_wss **handle = malloc(sizeof(*handle));
    if (handle == NULL) {
        (void)newim_harmony_wss_close(wss);
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    *handle = wss;
    napi_value result;
    if (napi_create_object(env, &result) != napi_ok ||
        napi_type_tag_object(env, result, &wss_type) != napi_ok ||
        napi_wrap(env, result, handle, finalize_wss, NULL, NULL) != napi_ok) {
        finalize_wss(env, handle, NULL);
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    return result;
}

static napi_value subscribe_wss(napi_env env, napi_callback_info info) {
    napi_value args[2];
    if (!arguments(env, info, 2, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_harmony_wss **handle = read_tagged(env, args[0], &wss_type);
    if (handle == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    uint8_t *body = NULL;
    size_t size = 0;
    int32_t status = read_text(env, args[1], 1024, &body, &size);
    if (status == NEWIM_NATIVE_OK) {
        status = newim_harmony_wss_subscribe(*handle, body, size);
    }
    free(body);
    if (status != NEWIM_NATIVE_OK) {
        return fail(env, status);
    }
    napi_value result;
    return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
}

static napi_value wss_result(napi_env env, newim_harmony_wss_event event, const char *body) {
    napi_value result, kind, detail, text;
    if (napi_create_object(env, &result) != napi_ok ||
        napi_create_uint32(env, event.kind, &kind) != napi_ok ||
        napi_create_uint32(env, event.detail, &detail) != napi_ok ||
        napi_create_string_utf8(env, body, event.size, &text) != napi_ok ||
        napi_set_named_property(env, result, "kind", kind) != napi_ok ||
        napi_set_named_property(env, result, "detail", detail) != napi_ok ||
        napi_set_named_property(env, result, "body", text) != napi_ok) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    return result;
}

static napi_value next_wss(napi_env env, napi_callback_info info) {
    napi_value args[1];
    if (!arguments(env, info, 1, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_harmony_wss **handle = read_tagged(env, args[0], &wss_type);
    if (handle == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_harmony_wss_event event;
    int32_t status = newim_harmony_wss_next(*handle, &event, NULL, 0);
    napi_value result;
    if (status == NEWIM_NATIVE_NO_EVENT) {
        return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
    }
    if (status == NEWIM_NATIVE_OK) {
        return wss_result(env, event, "");
    }
    if (status != NEWIM_NATIVE_BUFFER_TOO_SMALL) {
        return fail(env, status);
    }
    if (event.size == 0 || event.size > NEWIM_NATIVE_MAX_EVENT_BYTES) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    uint8_t *body = malloc(event.size);
    if (body == NULL) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    status = newim_harmony_wss_next(*handle, &event, body, event.size);
    result = status == NEWIM_NATIVE_OK ? wss_result(env, event, (char *)body) : fail(env, status);
    free(body);
    return result;
}

static napi_value close_wss(napi_env env, napi_callback_info info) {
    napi_value args[1];
    if (!arguments(env, info, 1, args)) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    newim_harmony_wss **handle = read_tagged(env, args[0], &wss_type);
    if (handle == NULL) {
        return fail(env, NEWIM_NATIVE_INVALID_INPUT);
    }
    if (*handle != NULL) {
        int32_t status = newim_harmony_wss_close(*handle);
        *handle = NULL;
        if (status != NEWIM_NATIVE_OK) {
            return fail(env, status);
        }
    }
    napi_value result;
    return napi_get_undefined(env, &result) == napi_ok ? result : NULL;
}

static napi_value register_exports(napi_env env, napi_value exports) {
    napi_property_descriptor properties[] = {
        {.utf8name = "abiVersion", .method = abi_version},
        {.utf8name = "open", .method = open_client},
        {.utf8name = "submit", .method = submit_event},
        {.utf8name = "next", .method = next_event},
        {.utf8name = "close", .method = close_client},
        {.utf8name = "wssOpen", .method = open_wss},
        {.utf8name = "wssSubscribe", .method = subscribe_wss},
        {.utf8name = "wssNext", .method = next_wss},
        {.utf8name = "wssClose", .method = close_wss},
    };
    if (napi_define_properties(env, exports, sizeof(properties) / sizeof(properties[0]), properties) != napi_ok) {
        return fail(env, NEWIM_NATIVE_INTERNAL_FAILURE);
    }
    return exports;
}

#ifdef NEWIM_NODE_HOST
NAPI_MODULE(newim_harmony, register_exports)
#else
static napi_module adapter = {
    .nm_version = 1,
    .nm_register_func = register_exports,
    .nm_modname = "newim_harmony",
};

__attribute__((constructor))
static void register_module(void) {
    napi_module_register(&adapter);
}
#endif
