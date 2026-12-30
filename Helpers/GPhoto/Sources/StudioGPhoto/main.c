/* One process owns one selected USB camera. No capture or settings writes.
 * Protocol v1 uses bounded tab-delimited lines over private stdin/stdout. */
#include "../CGPhoto/shim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static Camera *camera;
static GPContext *context;
static int opened;

static int close_camera(void) {
    int result = GP_OK;
    if (opened) result = gp_camera_exit(camera, context);
    if (camera) gp_camera_unref(camera);
    if (context) gp_context_unref(context);
    camera = NULL;
    context = NULL;
    opened = 0;
    return result;
}

static int valid_port(const char *port) {
    if (strncmp(port, "usb:", 4) != 0 || strlen(port) > 32) return 0;
    const char *bus = port + 4;
    size_t n = strspn(bus, "0123456789");
    if (!n || bus[n] != ',') return 0;
    const char *address = bus + n + 1;
    return *address && strspn(address, "0123456789") == strlen(address);
}

#define TRY(operation) do { result = (operation); if (result < GP_OK) goto done; } while (0)

static int open_camera(const char *model, const char *port) {
    CameraAbilitiesList *abilities = NULL;
    GPPortInfoList *ports = NULL;
    CameraList *devices = NULL;
    CameraAbilities descriptor;
    GPPortInfo info;
    int matches = 0, same_model = 0, result, index;
    if (camera || !valid_port(port) || !*model || strlen(model) >= sizeof(descriptor.model)
        || strcasestr(model, "FX3") || strcasestr(model, "X-S20")) return GP_ERROR_BAD_PARAMETERS;
    context = gp_context_new();
    if (!context) return GP_ERROR_NO_MEMORY;
    TRY(gp_list_new(&devices));
    TRY(gp_camera_autodetect(devices, context));
    int count = gp_list_count(devices);
    for (int i = 0; i < count; ++i) {
        const char *name = NULL, *address = NULL;
        TRY(gp_list_get_name(devices, i, &name));
        TRY(gp_list_get_value(devices, i, &address));
        if (name && !strcmp(name, model)) {
            ++same_model;
            if (address && !strcmp(address, port)) ++matches;
        }
    }
    if (matches != 1 || same_model != 1) { result = GP_ERROR_MODEL_NOT_FOUND; goto done; }
    TRY(gp_abilities_list_new(&abilities));
    TRY(gp_abilities_list_load(abilities, context));
    TRY(gp_abilities_list_lookup_model(abilities, model));
    index = result;
    TRY(gp_abilities_list_get_abilities(abilities, index, &descriptor));
    TRY(gp_port_info_list_new(&ports));
    TRY(gp_port_info_list_load(ports));
    TRY(gp_port_info_list_lookup_path(ports, port));
    index = result;
    TRY(gp_port_info_list_get_info(ports, index, &info));
    TRY(gp_camera_new(&camera));
    TRY(gp_camera_set_abilities(camera, descriptor));
    TRY(gp_camera_set_port_info(camera, info));
    TRY(gp_camera_init(camera, context));
    opened = 1;
    char *path = NULL;
    TRY(gp_camera_get_abilities(camera, &descriptor));
    TRY(gp_camera_get_port_info(camera, &info));
    TRY(gp_port_info_get_path(info, &path));
    if (strcmp(model, descriptor.model) || !path || strcmp(path, port)) result = GP_ERROR_MODEL_NOT_FOUND;
done:
    if (ports) gp_port_info_list_free(ports);
    if (abilities) gp_abilities_list_free(abilities);
    if (devices) gp_list_free(devices);
    if (result < GP_OK) close_camera();
    return result;
}

/* Only display the recognized, unambiguous text values. Buttons, actions,
 * files and all unrecognized widgets stay inside libgphoto2. */
typedef struct { const char *name, *key, *value; unsigned count; } Reading;
static int visit(CameraWidget *widget, Reading *fields, size_t depth, size_t *budget) {
    CameraWidgetType type;
    const char *name;
    if (!widget || depth > 12 || !*budget || gp_widget_get_type(widget, &type) < 0) return 0;
    --*budget;
    if (type == GP_WIDGET_WINDOW || type == GP_WIDGET_SECTION) {
        int n = gp_widget_count_children(widget);
        if (n < 0 || (size_t)n > *budget) return 0;
        for (int i = 0; i < n; ++i) {
            CameraWidget *child;
            if (gp_widget_get_child(widget, i, &child) < 0 || !visit(child, fields, depth+1, budget)) return 0;
        }
    } else if ((type == GP_WIDGET_TEXT || type == GP_WIDGET_RADIO || type == GP_WIDGET_MENU)
               && gp_widget_get_name(widget, &name) >= 0 && name) {
        for (Reading *f = fields; f->name; ++f) {
            if (strcmp(f->name, name)) continue;
            ++f->count;
            const char *value = NULL;
            if (gp_widget_get_value(widget, &value) < 0 || !value || !*value || strlen(value) > 96) continue;
            if (strpbrk(value, "\r\n\t") == NULL) f->value = value;
        }
    }
    return 1;
}

static int read_camera(char output[600]) {
    CameraWidget *root = NULL;
    Reading readings[] = {
        {"iso", "iso", NULL, 0}, {"aperture", "aperture", NULL, 0},
        {"shutterspeed", "shutter", NULL, 0}, {"whitebalance", "whiteBalance", NULL, 0}, {0}
    };
    size_t budget = 4096, used = 0;
    int result;
    if (!opened) return GP_ERROR_BAD_PARAMETERS;
    TRY(gp_camera_get_config(camera, &root, context));
    if (!visit(root, readings, 0, &budget)) { result = GP_ERROR_CORRUPTED_DATA; goto done; }
    for (Reading *f = readings; f->name; ++f) {
        if (f->count != 1 || !f->value) continue;
        int size = snprintf(output + used, 600 - used, "\t%s=%s", f->key, f->value);
        if (size < 0 || (size_t)size >= 600 - used) { result = GP_ERROR_CORRUPTED_DATA; goto done; }
        used += (size_t)size;
    }
    if (!used) result = GP_ERROR_NOT_SUPPORTED;
done:
    if (root) gp_widget_free(root);
    return result;
}

static const char *status(int result) {
    if (result >= 0) return "ok";
    if (result == GP_ERROR_CAMERA_BUSY || result == GP_ERROR_IO_USB_CLAIM || result == GP_ERROR_IO_LOCK) return "busy";
    if (result == GP_ERROR_MODEL_NOT_FOUND) return "missing";
    return "error";
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        puts(gp_library_version(GP_VERSION_SHORT)[0]);
        return 0;
    }
    if (argc != 1) return 1;
    char line[512], session[37] = "";
    unsigned sequence = 0;
    while (fgets(line, sizeof(line), stdin)) {
        char *newline = strchr(line, '\n');
        if (!newline) break;
        *newline = '\0';
        char *tail = line;
        char *version = strsep(&tail, "\t"), *id = strsep(&tail, "\t");
        char *number = strsep(&tail, "\t"), *action = strsep(&tail, "\t");
        if (strcmp(version, "1") || !id || strlen(id) != 36 || !number || !action
            || strspn(number, "0123456789") != strlen(number)
            || strtoul(number, NULL, 10) != ++sequence) break;
        if (sequence == 1) memcpy(session, id, sizeof(session));
        if (strcmp(session, id)) break;
        char output[600] = "";
        int result, closing = 0;
        if (sequence == 1 && !strcmp(action, "open") && tail) {
            char *model = strsep(&tail, "\t");
            if (!tail || strchr(tail, '\t')) break;
            result = open_camera(model, tail);
            if (result >= 0) snprintf(output, sizeof(output), "\t%s\t%s", model, tail);
        } else if (!strcmp(action, "read") && !tail) {
            result = read_camera(output);
        } else if (!strcmp(action, "close") && !tail) {
            result = close_camera();
            closing = 1;
        } else break;
        printf("1\t%s\t%u\t%s%s\n", session, sequence, status(result), result >= 0 ? output : "");
        if (fflush(stdout) || closing) break;
    }
    return close_camera() < 0 ? 1 : 0;
}
