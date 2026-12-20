/* Independently compiled callback-error fixtures. CASE is supplied by build.zig.
 *
 * Each case returns a nonzero status from exactly one callback so the host's
 * per-callback error mapping is exercised in isolation. The plugin otherwise
 * conforms to the serial runtime contract, so a rejection can only come from
 * the callback under test.
 */
#include "zpi_plugin_runtime.h"
#include <stdlib.h>
#include <string.h>

#ifndef CASE
#error CASE must select a fixture
#endif

struct instance { unsigned live; };
struct operation { unsigned polls; };

#if CASE != 2
static const zpi_value empty_object = {
    .tag = ZPI_VALUE_OBJECT, .flags = 0, .payload.object = { NULL, 0 },
};
#endif

static int32_t create(const zpi_host_v1 *host, void **out) {
    if (!host || !out || host->abi_major != ZPI_ABI_MAJOR) return 1;
#if CASE == 0
    *out = NULL;
    return 1; /* create fails: no instance may be installed */
#else
    *out = calloc(1, sizeof(struct instance));
    return *out ? 0 : 2;
#endif
}

static int32_t shutdown_plugin(void *opaque) {
    struct instance *instance = opaque;
#if CASE == 1
    (void)instance;
    return 1; /* shutdown rejection must keep the module loaded */
#else
    if (!instance) return 1;
    free(instance);
    return 0;
#endif
}

static uint32_t tool_count(void *opaque) { return opaque ? 1 : 0; }

static int32_t tool_at(void *opaque, uint32_t index, zpi_tool_v1 *tool) {
    if (!opaque || index || !tool) return 1;
#if CASE == 2
    return 7; /* metadata failure must not dispatch */
#else
    tool->name = (zpi_span){ (const uint8_t *)"error_case", 10 };
    tool->description = (zpi_span){ (const uint8_t *)"Error matrix", 12 };
    tool->parameters = empty_object;
    return 0;
#endif
}

static int32_t start(void *opaque, uint32_t index, const zpi_call_v1 *call, void **operation) {
    struct instance *instance = opaque;
    if (!instance || index || !call || !operation) return 1;
    (void)call;
#if CASE == 3
    *operation = NULL;
    return 9; /* start failure transfers no handle */
#else
    struct operation *created = calloc(1, sizeof(struct operation));
    if (!created) return 2;
    instance->live++;
    *operation = created;
    return 0;
#endif
}

static int32_t poll_operation(void *opaque, void *handle, zpi_poll_v1 *result) {
    struct operation *operation = handle;
    (void)opaque;
    if (!operation || !result) return 1;
#if CASE == 4
    return 3; /* poll callback failure */
#elif CASE == 7
    /* Terminal record with a nonzero reserved field: the host must reject it. */
    if (operation->polls++) {
        result->state = ZPI_POLL_CANCELED;
        result->reserved = 1;
        return 0;
    }
    return 0;
#elif CASE == 8
    /* A span with a null pointer and nonzero length is not a valid payload. */
    operation->polls++;
    result->state = ZPI_POLL_COMPLETE;
    result->output.value = (zpi_value){
        .tag = ZPI_VALUE_STRING, .flags = 0,
        .payload.span = { NULL, 5 },
    };
    return 0;
#else
    operation->polls++;
    result->state = ZPI_POLL_CANCELED;
    return 0;
#endif
}

static int32_t cancel_operation(void *opaque, void *handle) {
    (void)opaque;
    (void)handle;
#if CASE == 5
    return 4; /* cancel failure is reported, not silently ignored */
#else
    return 0;
#endif
}

static void destroy_operation(void *opaque, void *handle) {
    struct instance *instance = opaque;
    struct operation *operation = handle;
    if (!instance || !operation) return;
    if (instance->live) instance->live--;
    free(operation);
}

static const zpi_plugin_v1 plugin = {
    ZPI_ABI_MAJOR, ZPI_ABI_MINOR, sizeof(zpi_plugin_v1), 0,
    ZPI_CAP_TOOLS,
    create, shutdown_plugin, tool_count, tool_at,
    start, poll_operation, cancel_operation, destroy_operation,
    { (const uint8_t *)"error-matrix", 12 },
};

const zpi_plugin_header_v1 *zpi_plugin_descriptor_v1(void) {
    return (const zpi_plugin_header_v1 *)&plugin;
}
