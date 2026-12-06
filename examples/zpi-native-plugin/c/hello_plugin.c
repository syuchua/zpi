/* Minimal standalone C native plugin for Zpi (experimental C ABI v1).
 *
 * Build on macOS:
 *   cc -std=c11 -O2 -shared -fPIC -I../../../include hello_plugin.c -o libzpi-native-hello.dylib
 * Build on Linux:
 *   cc -std=c11 -O2 -shared -fPIC -I../../../include hello_plugin.c -o libzpi-native-hello.so
 * Run:
 *   zpi --native-plugin ./libzpi-native-hello.dylib -p "Call native_hello with name Ada"
 */
#include "zpi_plugin_runtime.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct plugin_instance {
    unsigned live_ops;
    unsigned live_outputs;
};

struct hello_op {
    struct plugin_instance *owner;
    char *name;
    size_t name_len;
    int canceled;
    int completed;
};

struct owned_text {
    struct plugin_instance *owner;
    uint8_t bytes[];
};

static const uint8_t k_plugin_name[] = "native-hello-c";
static const uint8_t k_tool_name[] = "native_hello";
static const uint8_t k_tool_desc[] = "Return a greeting from a standalone C native plugin.";

static const uint8_t k_type[] = "type";
static const uint8_t k_properties[] = "properties";
static const uint8_t k_additional[] = "additionalProperties";
static const uint8_t k_name[] = "name";
static const uint8_t k_object[] = "object";
static const uint8_t k_string[] = "string";

static const zpi_entry k_name_schema[] = {
    { { k_type, sizeof(k_type) - 1 }, { ZPI_VALUE_STRING, 0, { .span = { k_string, sizeof(k_string) - 1 } } } },
};
static const zpi_entry k_props_schema[] = {
    { { k_name, sizeof(k_name) - 1 }, { ZPI_VALUE_OBJECT, 0, { .object = { k_name_schema, 1 } } } },
};
static const zpi_entry k_root_schema[] = {
    { { k_type, sizeof(k_type) - 1 }, { ZPI_VALUE_STRING, 0, { .span = { k_object, sizeof(k_object) - 1 } } } },
    { { k_properties, sizeof(k_properties) - 1 }, { ZPI_VALUE_OBJECT, 0, { .object = { k_props_schema, 1 } } } },
    { { k_additional, sizeof(k_additional) - 1 }, { ZPI_VALUE_BOOL, 0, { .boolean = 0 } } },
};
static const zpi_value k_tool_parameters = {
    .tag = ZPI_VALUE_OBJECT,
    .flags = 0,
    .payload.object = { k_root_schema, 3 },
};

static int32_t plugin_create(const zpi_host_v1 *host, void **out_instance) {
    if (!host || !out_instance) return 1;
    if (host->abi_major != ZPI_ABI_MAJOR || !(host->capabilities & ZPI_CAP_TOOLS)) return 1;
    struct plugin_instance *inst = calloc(1, sizeof(*inst));
    if (!inst) return 2;
    *out_instance = inst;
    return 0;
}

static int32_t plugin_shutdown(void *opaque) {
    struct plugin_instance *inst = opaque;
    if (!inst || inst->live_ops != 0 || inst->live_outputs != 0) return 1;
    free(inst);
    return 0;
}

static uint32_t plugin_tool_count(void *opaque) {
    return opaque ? 1u : 0u;
}

static int32_t plugin_tool_at(void *opaque, uint32_t index, zpi_tool_v1 *out) {
    if (!opaque || index != 0 || !out) return 1;
    out->name = (zpi_span){ k_tool_name, sizeof(k_tool_name) - 1 };
    out->description = (zpi_span){ k_tool_desc, sizeof(k_tool_desc) - 1 };
    out->parameters = k_tool_parameters;
    return 0;
}

static void release_owned_text(void *opaque) {
    struct owned_text *buf = opaque;
    if (!buf) return;
    buf->owner->live_outputs--;
    free(buf);
}

static int32_t plugin_start(void *opaque, uint32_t index, const zpi_call_v1 *call, void **out_op) {
    if (!opaque || index != 0 || !call || !out_op) return 1;
    struct plugin_instance *inst = opaque;

    const uint8_t *name_ptr = (const uint8_t *)"world";
    size_t name_len = 5;
    if (call->arguments.tag == ZPI_VALUE_OBJECT) {
        const zpi_object obj = call->arguments.payload.object;
        for (size_t i = 0; i < obj.len; i++) {
            const zpi_entry *e = &obj.ptr[i];
            if (e->key.len == 4 && memcmp(e->key.ptr, "name", 4) == 0 && e->value.tag == ZPI_VALUE_STRING) {
                if (e->value.payload.span.len > 0 && e->value.payload.span.len <= 256) {
                    name_ptr = e->value.payload.span.ptr;
                    name_len = e->value.payload.span.len;
                }
                break;
            }
        }
    }

    struct hello_op *op = calloc(1, sizeof(*op));
    if (!op) return 2;
    op->name = malloc(name_len + 1);
    if (!op->name) {
        free(op);
        return 2;
    }
    memcpy(op->name, name_ptr, name_len);
    op->name[name_len] = '\0';
    op->name_len = name_len;
    op->owner = inst;
    inst->live_ops++;
    *out_op = op;
    return 0;
}

static int32_t plugin_poll(void *opaque, void *handle, zpi_poll_v1 *out) {
    if (!opaque || !handle || !out) return 1;
    struct plugin_instance *inst = opaque;
    struct hello_op *op = handle;
    memset(out, 0, sizeof(*out));
    if (op->canceled) {
        out->state = ZPI_POLL_CANCELED;
        return 0;
    }
    static const char prefix[] = "Hello from C native plugin, ";
    const size_t prefix_len = sizeof(prefix) - 1;
    const size_t total = prefix_len + op->name_len + 1;
    struct owned_text *buf = malloc(sizeof(*buf) + total);
    if (!buf) return 2;
    buf->owner = inst;
    memcpy(buf->bytes, prefix, prefix_len);
    memcpy(buf->bytes + prefix_len, op->name, op->name_len);
    buf->bytes[prefix_len + op->name_len] = '!';
    inst->live_outputs++;
    op->completed = 1;

    out->state = ZPI_POLL_COMPLETE;
    out->output.value.tag = ZPI_VALUE_STRING;
    out->output.value.flags = 0;
    out->output.value.payload.span = (zpi_span){ buf->bytes, total };
    out->output.context = buf;
    out->output.release = release_owned_text;
    return 0;
}

static int32_t plugin_cancel(void *opaque, void *handle) {
    if (!opaque || !handle) return 1;
    ((struct hello_op *)handle)->canceled = 1;
    return 0;
}

static void plugin_destroy(void *opaque, void *handle) {
    if (!opaque || !handle) return;
    struct plugin_instance *inst = opaque;
    struct hello_op *op = handle;
    inst->live_ops--;
    free(op->name);
    free(op);
}

static const zpi_plugin_v1 k_descriptor = {
    .abi_major = ZPI_ABI_MAJOR,
    .abi_minor = ZPI_ABI_MINOR,
    .struct_size = sizeof(zpi_plugin_v1),
    .reserved = 0,
    .required_capabilities = ZPI_CAP_VALUES | ZPI_CAP_TOOLS,
    .create = plugin_create,
    .shutdown = plugin_shutdown,
    .tool_count = plugin_tool_count,
    .tool_at = plugin_tool_at,
    .start = plugin_start,
    .poll = plugin_poll,
    .cancel = plugin_cancel,
    .destroy = plugin_destroy,
    .name = { k_plugin_name, sizeof(k_plugin_name) - 1 },
};

const zpi_plugin_header_v1 *zpi_plugin_descriptor_v1(void) {
    return (const zpi_plugin_header_v1 *)&k_descriptor;
}
