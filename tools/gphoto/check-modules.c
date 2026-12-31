#include <dlfcn.h>
#include <gphoto2/gphoto2.h>
#include <stdio.h>

/* Load module interfaces and the static driver catalogue only.  Do not
 * enumerate ports, auto-detect devices, open a camera, or change settings. */
int main(int argc, char **argv) {
    if (argc != 3) {
        fputs("Expected USB and PTP module paths\n", stderr);
        return 1;
    }

    void *usb = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!usb) {
        fprintf(stderr, "Cannot load USB module: %s\n", dlerror());
        return 2;
    }
    void *ptp = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
    if (!ptp) {
        fprintf(stderr, "Cannot load PTP module: %s\n", dlerror());
        dlclose(usb);
        return 2;
    }

    GPPortType (*kind)(void) = (GPPortType (*)(void))dlsym(usb, "gp_port_library_type");
    if (!kind || kind() != GP_PORT_USB || !dlsym(ptp, "camera_abilities")) {
        fputs("USB or PTP module interface is missing\n", stderr);
        dlclose(ptp);
        dlclose(usb);
        return 3;
    }
    puts("USB module and PTP driver loaded");

    CameraAbilitiesList *list = NULL;
    GPContext *context = gp_context_new();
    if (!context || gp_abilities_list_new(&list) < 0 ||
        gp_abilities_list_load(list, context) < 0) {
        fputs("Cannot load the local driver catalogue\n", stderr);
        if (list) gp_abilities_list_free(list);
        if (context) gp_context_unref(context);
        dlclose(ptp);
        dlclose(usb);
        return 4;
    }
    int count = gp_abilities_list_count(list);
    printf("Local driver catalogue entries: %d\n", count);
    gp_abilities_list_free(list);
    gp_context_unref(context);
    dlclose(ptp);
    dlclose(usb);
    return count > 0 ? 0 : 5;
}
