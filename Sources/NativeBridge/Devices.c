#include "NativeBridge.h"
#include "NetworkHeartbeat.h"
#include <libimobiledevice/libimobiledevice.h>
#include <libimobiledevice/lockdown.h>
#include <libimobiledevice/afc.h>
#include <libimobiledevice/house_arrest.h>
#include <libimobiledevice/installation_proxy.h>
#include <plist/plist.h>
#include <dirent.h>
#include <sys/stat.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <uuid/uuid.h>
#include <pthread.h>
#include <time.h>
#include <inttypes.h>

void rs_free(void *pointer) { free(pointer); }

static void fail(char **error, const char *stage, int code) {
    if (error && !*error) asprintf(error, "%s (%d)", stage, code);
}

static void copy_value(plist_t target, const char *key, lockdownd_client_t client,
                       const char *device_key) {
    plist_t value = NULL;
    if (lockdownd_get_value(client, NULL, device_key, &value) == LOCKDOWN_E_SUCCESS && value)
        plist_dict_set_item(target, key, value);
}

// All discovery and installation paths use the same pairing and identity checks.
static int connect_device(const char *udid, const char *address, enum idevice_options options,
                          idevice_t *device, lockdownd_client_t *client, int *network,
                          rs_network_heartbeat **heartbeat, char **error) {
    int code;
    if (address) {
        code = idevice_new_with_options(device, udid, IDEVICE_LOOKUP_USBMUX);
        *network = code != IDEVICE_E_SUCCESS;
        if (*network) code = idevice_new_with_network_address(device, udid, address);
    } else {
        code = idevice_new_with_options(device, udid, options);
    }
    if (code != IDEVICE_E_SUCCESS) {
        fail(error, address
             ? "无法连接指定地址：请确认 IP 正确、设备在线且已通过 USB 配对"
             : "设备已断开，请连接 USB 或确认局域网设备可被系统发现", code);
        return code;
    }
    code = lockdownd_client_new_with_handshake(*device, client, "ReSign");
    if (code != LOCKDOWN_E_SUCCESS) {
        fail(error, "设备握手失败：请解锁设备，确认配对有效、地址正确，并允许 ReSign 访问本地网络", code);
        return code;
    }
    if (address) {
        plist_t value = NULL;
        char *actual = NULL;
        code = lockdownd_get_value(*client, NULL, "UniqueDeviceID", &value);
        if (value) plist_get_string_val(value, &actual);
        int matches = code == LOCKDOWN_E_SUCCESS && actual && !strcmp(actual, udid);
        free(actual);
        if (value) plist_free(value);
        if (!matches) {
            fail(error, "该地址的设备身份与所选设备不符，或无法确认设备身份，请更新 IP 地址", code ? code : -1);
            return -1;
        }
    }
    if (address && *network)
        return rs_network_heartbeat_start(*device, *client, heartbeat, error);
    return 0;
}

static plist_t device_item(const char *udid, const char *address, int network) {
    plist_t item = plist_new_dict();
    plist_dict_set_item(item, "udid", plist_new_string(udid));
    idevice_t device = NULL;
    lockdownd_client_t client = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    char *error = NULL;
    int result = connect_device(udid, address,
                                network ? IDEVICE_LOOKUP_NETWORK : IDEVICE_LOOKUP_USBMUX,
                                &device, &client, &network, &heartbeat, &error);
    plist_dict_set_item(item, "connectionType", plist_new_string(network ? "network" : "usb"));
    if (address && network) plist_dict_set_item(item, "networkAddress", plist_new_string(address));
    plist_dict_set_item(item, "trusted", plist_new_bool(result == 0));
    if (result == 0) {
        copy_value(item, "name", client, "DeviceName");
        copy_value(item, "productType", client, "ProductType");
        copy_value(item, "osVersion", client, "ProductVersion");
    } else {
        plist_dict_set_item(item, "connectionError", plist_new_string(error ? error : "设备连接失败"));
    }
    free(error);
    rs_network_heartbeat_free(heartbeat);
    if (client) lockdownd_client_free(client);
    if (device) idevice_free(device);
    return item;
}

static char *json_string(plist_t value, char **error) {
    char *json = NULL;
    uint32_t length = 0;
    plist_to_json(value, &json, &length, 0);
    plist_free(value);
    if (!json) fail(error, "无法序列化设备信息", -1);
    return json;
}

char *rs_network_device_json(const char *udid, const char *address, char **error) {
    if (!udid || !*udid || !address || !*address) {
        fail(error, "设备 UDID 和 IP 地址不能为空", -1);
        return NULL;
    }
    return json_string(device_item(udid, address, 1), error);
}

char *rs_devices_json(char **error) {
    idevice_info_t *devices = NULL;
    int count = 0;
    idevice_error_t code = idevice_get_device_list_extended(&devices, &count);
    if (code != IDEVICE_E_SUCCESS) {
        fail(error, "无法读取 USB／局域网设备列表", code);
        return NULL;
    }
    plist_t array = plist_new_array();
    for (int i = 0; i < count; i++) {
        idevice_info_t info = devices[i];
        int duplicate = 0;
        for (int j = 0; j < i; j++) {
            if (!strcmp(devices[j]->udid, info->udid)) { duplicate = 1; break; }
        }
        if (duplicate) continue;
        // A device can appear on both transports; show it once and prefer USB.
        for (int j = i + 1; j < count; j++) {
            if (!strcmp(devices[j]->udid, info->udid) && devices[j]->conn_type == CONNECTION_USBMUXD) {
                info = devices[j];
                break;
            }
        }
        plist_array_append_item(array, device_item(info->udid, NULL, info->conn_type == CONNECTION_NETWORK));
    }
    idevice_device_list_extended_free(devices);
    return json_string(array, error);
}

static int lookup_app(instproxy_client_t client, const char *bundle_id,
                       const char *version, int *exists) {
    const char *ids[] = {bundle_id, NULL};
    plist_t result = NULL;
    instproxy_error_t code = instproxy_lookup(client, ids, NULL, &result);
    if (code != INSTPROXY_E_SUCCESS) {
        if (result) plist_free(result);
        return code;
    }
    plist_t app = result ? plist_dict_get_item(result, bundle_id) : NULL;
    *exists = app != NULL;
    int matched = 0;
    if (app && version) {
        char *installed_version = NULL;
        plist_t value = plist_dict_get_item(app, "CFBundleVersion");
        if (value) plist_get_string_val(value, &installed_version);
        matched = installed_version && strcmp(installed_version, version) == 0;
        free(installed_version);
    }
    if (result) plist_free(result);
    return version && !matched ? -10001 : 0;
}

struct install_status {
    pthread_mutex_t mutex;
    pthread_cond_t condition;
    int complete;
    int code;
    char *message;
};

static void installation_status(plist_t command, plist_t status, void *context) {
    (void)command;
    struct install_status *state = context;
    char *name = NULL, *description = NULL, *status_name = NULL;
    uint64_t raw_code = 0;
    int code = instproxy_status_get_error(status, &name, &description, &raw_code);
    instproxy_status_get_name(status, &status_name);
    if (code != INSTPROXY_E_SUCCESS || (status_name && !strcmp(status_name, "Complete"))) {
        pthread_mutex_lock(&state->mutex);
        if (!state->complete) {
            state->code = code;
            if (code != INSTPROXY_E_SUCCESS)
                asprintf(&state->message, "iOS 安装失败：%s；%s（0x%" PRIx64 "）",
                         name ? name : "未知错误", description ? description : "未提供说明", raw_code);
            state->complete = 1;
            pthread_cond_signal(&state->condition);
        }
        pthread_mutex_unlock(&state->mutex);
    }
    free(name); free(description); free(status_name);
}

int rs_install(const char *udid, const char *address, const char *ipa_path, const char *bundle_id,
               const char *bundle_version, char **error) {
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    lockdownd_service_descriptor_t service = NULL;
    afc_client_t afc = NULL;
    instproxy_client_t proxy = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    FILE *input = NULL;
    uint64_t handle = 0;
    int result = -1;
    char staging[160] = {0};
    char **info = NULL;
    struct install_status state = {
        .mutex = PTHREAD_MUTEX_INITIALIZER, .condition = PTHREAD_COND_INITIALIZER,
        .complete = 0, .code = -1, .message = NULL
    };
    int network = 0;
    int code = connect_device(udid, address, IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK,
                              &device, &lockdown, &network, &heartbeat, error);
    if (code != 0) goto cleanup;
    code = lockdownd_start_service(lockdown, "com.apple.afc", &service);
    if (code != 0) { fail(error, "无法启动文件传输服务", code); goto cleanup; }
    code = afc_client_new(device, service, &afc);
    if (code != 0) { fail(error, "无法连接文件传输服务", code); goto cleanup; }
    lockdownd_service_descriptor_free(service); service = NULL;
    lockdownd_client_free(lockdown); lockdown = NULL;

    code = afc_get_file_info(afc, "PublicStaging", &info);
    if (info) afc_dictionary_free(info);
    if (code == AFC_E_OBJECT_NOT_FOUND) {
        code = afc_make_directory(afc, "PublicStaging");
        if (code != 0) { fail(error, "无法创建设备暂存目录", code); goto cleanup; }
    } else if (code != 0) {
        if (!rs_network_heartbeat_check(heartbeat, error))
            fail(error, "无法读取设备暂存目录信息，文件传输连接异常", code);
        goto cleanup;
    }
    uuid_t uuid; char uuid_text[37]; uuid_generate(uuid); uuid_unparse_lower(uuid, uuid_text);
    snprintf(staging, sizeof(staging), "PublicStaging/resign-%s.ipa", uuid_text);
    input = fopen(ipa_path, "rb");
    if (!input) { fail(error, "无法读取签名后的 IPA", errno); goto cleanup; }
    code = afc_file_open(afc, staging, AFC_FOPEN_WRONLY, &handle);
    if (code != 0) { fail(error, "无法打开设备暂存文件", code); goto cleanup; }
    char buffer[256 * 1024];
    size_t length;
    while ((length = fread(buffer, 1, sizeof(buffer), input)) > 0) {
        if (rs_network_heartbeat_check(heartbeat, error)) goto cleanup;
        uint32_t offset = 0;
        while (offset < length) {
            uint32_t written = 0;
            code = afc_file_write(afc, handle, buffer + offset, (uint32_t)length - offset, &written);
            if (code != 0 || written == 0) { fail(error, "传输中断", code); goto cleanup; }
            offset += written;
        }
    }
    if (ferror(input)) { fail(error, "读取 IPA 失败", errno); goto cleanup; }
    code = afc_file_close(afc, handle); handle = 0;
    if (code != 0) { fail(error, "关闭设备暂存文件失败", code); goto cleanup; }
    fclose(input); input = NULL;
    code = instproxy_client_start_service(device, &proxy, "ReSign");
    if (code != 0) { fail(error, "无法连接安装服务", code); goto cleanup; }
    int exists = 0;
    code = lookup_app(proxy, bundle_id, NULL, &exists);
    if (code != 0) { fail(error, "无法读取设备上的应用记录", code); goto cleanup; }
    plist_t options = instproxy_client_options_new();
    instproxy_client_options_add(options, "PackageType", "Developer", NULL);
    code = exists ? instproxy_upgrade(proxy, staging, options, installation_status, &state)
                  : instproxy_install(proxy, staging, options, installation_status, &state);
    instproxy_client_options_free(options);
    if (code != INSTPROXY_E_SUCCESS) {
        fail(error, "无法提交 iOS 安装请求", code);
        goto cleanup;
    }
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += 600;
    pthread_mutex_lock(&state.mutex);
    int wait_result = 0;
    while (!state.complete && wait_result == 0)
        wait_result = pthread_cond_timedwait(&state.condition, &state.mutex, &deadline);
    int completed = state.complete;
    int installation_code = state.code;
    if (completed && installation_code != 0 && error && !*error)
        *error = state.message ? strdup(state.message) : strdup("iOS 安装失败。");
    pthread_mutex_unlock(&state.mutex);
    // Free joins the receive thread before the callback context can leave scope.
    instproxy_client_free(proxy); proxy = NULL;
    if (!completed) { fail(error, "安装未在十分钟内完成，请重新连接设备后重试", wait_result); goto cleanup; }
    if (installation_code != 0) goto cleanup;
    code = instproxy_client_start_service(device, &proxy, "ReSign");
    if (code != 0) { fail(error, "安装完成后无法重新连接设备", code); goto cleanup; }
    code = lookup_app(proxy, bundle_id, bundle_version, &exists);
    if (code != 0) { fail(error, "安装后未找到对应版本的应用", code); goto cleanup; }
    result = 0;
cleanup:
    if (input) fclose(input);
    if (handle && afc) afc_file_close(afc, handle);
    if (afc && staging[0]) afc_remove_path(afc, staging);
    if (proxy) instproxy_client_free(proxy);
    if (afc) afc_client_free(afc);
    if (service) lockdownd_service_descriptor_free(service);
    rs_network_heartbeat_free(heartbeat);
    if (lockdown) lockdownd_client_free(lockdown);
    if (device) idevice_free(device);
    free(state.message);
    pthread_cond_destroy(&state.condition);
    pthread_mutex_destroy(&state.mutex);
    return result;
}

/* ---- house_arrest (VendDocuments) container operations ---- */

static int normalize_doc_path(const char *relative, int allow_root, char *out, size_t out_size, char **error) {
    if (!relative) {
        if (!allow_root) { fail(error, "容器路径不能为空", -1); return -1; }
        relative = "";
    }
    if (relative[0] == '\0') {
        if (!allow_root) { fail(error, "容器路径不能为空", -1); return -1; }
        if (snprintf(out, out_size, "Documents") >= (int)out_size) { fail(error, "容器路径过长", -1); return -1; }
        return 0;
    }
    if (relative[0] == '/' || strchr(relative, '\\')) {
        fail(error, "容器相对路径无效", -1);
        return -1;
    }
    const char *cursor = relative;
    while (*cursor) {
        const char *slash = strchr(cursor, '/');
        size_t len = slash ? (size_t)(slash - cursor) : strlen(cursor);
        if (len == 0 || (len == 1 && cursor[0] == '.') || (len == 2 && cursor[0] == '.' && cursor[1] == '.')) {
            fail(error, "容器相对路径包含非法组件", -1);
            return -1;
        }
        if (!slash) break;
        cursor = slash + 1;
    }
    int written = snprintf(out, out_size, "Documents/%s", relative);
    if (written < 0 || (size_t)written >= out_size) {
        fail(error, "容器路径过长", -1);
        return -1;
    }
    return 0;
}

static int open_container_afc(const char *udid, const char *address, const char *bundle_id,
                              idevice_t *device, lockdownd_client_t *lockdown,
                              house_arrest_client_t *house_arrest, afc_client_t *afc,
                              rs_network_heartbeat **heartbeat, char **error) {
    if (!udid || !*udid || !bundle_id || !*bundle_id) {
        fail(error, "设备 UDID 和宿主 Bundle ID 不能为空", -1);
        return -1;
    }
    int network = 0;
    int code = connect_device(udid, address, IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK,
                              device, lockdown, &network, heartbeat, error);
    if (code != 0) return code;
    code = house_arrest_client_start_service(*device, house_arrest, "ReSign");
    if (code != HOUSE_ARREST_E_SUCCESS) {
        fail(error, "无法启动应用容器访问服务（house_arrest）", code);
        return code;
    }
    code = house_arrest_send_command(*house_arrest, "VendDocuments", bundle_id);
    if (code != HOUSE_ARREST_E_SUCCESS) {
        fail(error, "无法请求访问宿主应用的 Documents 目录", code);
        return code;
    }
    plist_t response = NULL;
    code = house_arrest_get_result(*house_arrest, &response);
    if (code != HOUSE_ARREST_E_SUCCESS || !response) {
        if (response) plist_free(response);
        fail(error, "未收到宿主应用容器的授权响应", code ? code : -1);
        return code ? code : -1;
    }
    char *status = NULL;
    char *ha_error = NULL;
    plist_t status_node = plist_dict_get_item(response, "Status");
    plist_t error_node = plist_dict_get_item(response, "Error");
    if (status_node) plist_get_string_val(status_node, &status);
    if (error_node) plist_get_string_val(error_node, &ha_error);
    int ok = status && strcmp(status, "Complete") == 0;
    if (!ok && error && !*error) {
        asprintf(error, "无法访问应用容器「%s」：%s", bundle_id,
                 ha_error ? ha_error : "请确认宿主已安装且开启文件共享");
    }
    free(status);
    free(ha_error);
    plist_free(response);
    if (!ok) return -1;
    code = afc_client_new_from_house_arrest_client(*house_arrest, afc);
    if (code != AFC_E_SUCCESS) {
        fail(error, "无法建立容器文件传输会话", code);
        return code;
    }
    return 0;
}

static void close_container_afc(idevice_t device, lockdownd_client_t lockdown,
                                house_arrest_client_t house_arrest, afc_client_t afc,
                                rs_network_heartbeat *heartbeat) {
    if (afc) afc_client_free(afc);
    if (house_arrest) house_arrest_client_free(house_arrest);
    rs_network_heartbeat_free(heartbeat);
    if (lockdown) lockdownd_client_free(lockdown);
    if (device) idevice_free(device);
}

static void afc_info_parse(char **info, int *is_dir, int *is_reg, uint64_t *size) {
    *is_dir = 0;
    if (is_reg) *is_reg = 0;
    *size = 0;
    if (!info) return;
    for (int i = 0; info[i] && info[i + 1]; i += 2) {
        if (!strcmp(info[i], "st_ifmt")) {
            *is_dir = !strcmp(info[i + 1], "S_IFDIR");
            if (is_reg) *is_reg = !strcmp(info[i + 1], "S_IFREG");
        } else if (!strcmp(info[i], "st_size")) {
            *size = strtoull(info[i + 1], NULL, 10);
        }
    }
}

static int afc_make_directories_recursive(afc_client_t afc, const char *path, char **error) {
    char copy[PATH_MAX];
    if (strlen(path) >= sizeof(copy)) { fail(error, "容器目录路径过长", -1); return -1; }
    strcpy(copy, path);
    for (char *p = copy; *p; p++) {
        if (*p == '/' && p != copy) {
            *p = '\0';
            afc_error_t code = afc_make_directory(afc, copy);
            if (code != AFC_E_SUCCESS && code != AFC_E_OBJECT_EXISTS) {
                char **info = NULL;
                int exists = (afc_get_file_info(afc, copy, &info) == AFC_E_SUCCESS);
                if (info) afc_dictionary_free(info);
                if (!exists) { fail(error, "无法创建容器目录", code); return code; }
            }
            *p = '/';
        }
    }
    afc_error_t code = afc_make_directory(afc, copy);
    if (code != AFC_E_SUCCESS && code != AFC_E_OBJECT_EXISTS) {
        char **info = NULL;
        int exists = (afc_get_file_info(afc, copy, &info) == AFC_E_SUCCESS);
        if (info) afc_dictionary_free(info);
        if (!exists) { fail(error, "无法创建容器目录", code); return code; }
    }
    return 0;
}

static int afc_read_file_to_local(afc_client_t afc, rs_network_heartbeat *heartbeat,
                                  const char *remote_path, const char *local_path,
                                  int *afc_code_out, char **error) {
    uint64_t handle = 0;
    FILE *output = NULL;
    int result = -1;
    if (afc_code_out) *afc_code_out = AFC_E_SUCCESS;
    afc_error_t code = afc_file_open(afc, remote_path, AFC_FOPEN_RDONLY, &handle);
    if (code != AFC_E_SUCCESS) {
        if (afc_code_out) *afc_code_out = code;
        if (error && !*error) asprintf(error, "无法打开容器文件「%s」（%d）", remote_path, code);
        goto done;
    }
    output = fopen(local_path, "wb");
    if (!output) { fail(error, "无法创建本地临时文件", errno); goto done; }
    char buffer[256 * 1024];
    for (;;) {
        if (rs_network_heartbeat_check(heartbeat, error)) goto done;
        uint32_t bytes_read = 0;
        code = afc_file_read(afc, handle, buffer, sizeof(buffer), &bytes_read);
        if (code != AFC_E_SUCCESS) {
            if (afc_code_out) *afc_code_out = code;
            if (error && !*error) asprintf(error, "读取容器文件「%s」失败（%d）", remote_path, code);
            goto done;
        }
        if (bytes_read == 0) break;
        if (fwrite(buffer, 1, bytes_read, output) != bytes_read) {
            fail(error, "写入本地文件失败", errno);
            goto done;
        }
    }
    if (fclose(output) != 0) { output = NULL; fail(error, "刷新本地文件失败", errno); goto done; }
    output = NULL;
    result = 0;
done:
    if (output) fclose(output);
    if (handle) afc_file_close(afc, handle);
    if (result != 0 && local_path) remove(local_path);
    return result;
}

static int afc_write_local_file(afc_client_t afc, rs_network_heartbeat *heartbeat,
                                const char *local_path, const char *remote_path, char **error) {
    FILE *input = fopen(local_path, "rb");
    if (!input) { fail(error, "无法读取待上传的本地文件", errno); return -1; }
    uint64_t handle = 0;
    int result = -1;
    afc_error_t code = afc_file_open(afc, remote_path, AFC_FOPEN_WRONLY, &handle);
    if (code != AFC_E_SUCCESS) { fail(error, "无法创建容器目标文件", code); goto done; }
    char buffer[256 * 1024];
    size_t length = 0;
    while ((length = fread(buffer, 1, sizeof(buffer), input)) > 0) {
        if (rs_network_heartbeat_check(heartbeat, error)) goto done;
        uint32_t offset = 0;
        while (offset < length) {
            uint32_t written = 0;
            code = afc_file_write(afc, handle, buffer + offset, (uint32_t)length - offset, &written);
            if (code != AFC_E_SUCCESS || written == 0) {
                fail(error, "上传文件到容器时传输中断", code);
                goto done;
            }
            offset += written;
        }
    }
    if (ferror(input)) { fail(error, "读取本地文件失败", errno); goto done; }
    code = afc_file_close(afc, handle); handle = 0;
    if (code != AFC_E_SUCCESS) { fail(error, "关闭容器文件失败", code); goto done; }
    result = 0;
done:
    if (handle) afc_file_close(afc, handle);
    fclose(input);
    return result;
}

static int afc_push_dir_recursive(afc_client_t afc, rs_network_heartbeat *heartbeat,
                                  const char *local_dir, const char *remote_dir, char **error) {
    struct stat st;
    if (lstat(local_dir, &st) != 0 || !S_ISDIR(st.st_mode)) {
        fail(error, "待上传的本地目录不存在或不是普通目录", errno ? errno : -1);
        return -1;
    }
    if (afc_make_directories_recursive(afc, remote_dir, error) != 0) return -1;
    DIR *dir = opendir(local_dir);
    if (!dir) { fail(error, "无法遍历待上传的本地目录", errno); return -1; }
    int result = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        if (rs_network_heartbeat_check(heartbeat, error)) { result = -1; break; }
        char local_child[PATH_MAX];
        char remote_child[PATH_MAX];
        if (snprintf(local_child, sizeof(local_child), "%s/%s", local_dir, entry->d_name) >= (int)sizeof(local_child) ||
            snprintf(remote_child, sizeof(remote_child), "%s/%s", remote_dir, entry->d_name) >= (int)sizeof(remote_child)) {
            fail(error, "上传路径过长", -1);
            result = -1;
            break;
        }
        struct stat child_st;
        if (lstat(local_child, &child_st) != 0) {
            fail(error, "无法读取本地文件属性", errno);
            result = -1;
            break;
        }
        if (S_ISDIR(child_st.st_mode)) {
            if (afc_push_dir_recursive(afc, heartbeat, local_child, remote_child, error) != 0) {
                result = -1;
                break;
            }
        } else if (S_ISREG(child_st.st_mode)) {
            if (afc_write_local_file(afc, heartbeat, local_child, remote_child, error) != 0) {
                result = -1;
                break;
            }
        } else {
            fail(error, "待上传目录包含符号链接或特殊文件，已拒绝上传", -1);
            result = -1;
            break;
        }
    }
    closedir(dir);
    return result;
}

static int afc_pull_dir_recursive(afc_client_t afc, rs_network_heartbeat *heartbeat,
                                  const char *remote_dir, const char *local_dir,
                                  int *skipped_count, char **error) {
    if (mkdir(local_dir, 0700) != 0 && errno != EEXIST) {
        fail(error, "无法创建本地备份目录", errno);
        return -1;
    }
    char **entries = NULL;
    afc_error_t code = afc_read_directory(afc, remote_dir, &entries);
    if (code != AFC_E_SUCCESS) {
        if (code == AFC_E_PERM_DENIED || code == AFC_E_OBJECT_NOT_FOUND) {
            if (skipped_count) (*skipped_count)++;
            return 0;
        }
        fail(error, "无法读取容器目录内容", code);
        return -1;
    }
    int result = 0;
    for (int i = 0; entries && entries[i]; i++) {
        if (!strcmp(entries[i], ".") || !strcmp(entries[i], "..")) continue;
        if (rs_network_heartbeat_check(heartbeat, error)) { result = -1; break; }
        char remote_child[PATH_MAX];
        char local_child[PATH_MAX];
        if (snprintf(remote_child, sizeof(remote_child), "%s/%s", remote_dir, entries[i]) >= (int)sizeof(remote_child) ||
            snprintf(local_child, sizeof(local_child), "%s/%s", local_dir, entries[i]) >= (int)sizeof(local_child)) {
            fail(error, "备份路径过长", -1);
            result = -1;
            break;
        }
        char **info = NULL;
        code = afc_get_file_info(afc, remote_child, &info);
        if (code != AFC_E_SUCCESS) {
            if (info) afc_dictionary_free(info);
            if (code == AFC_E_PERM_DENIED || code == AFC_E_OBJECT_NOT_FOUND) {
                if (skipped_count) (*skipped_count)++;
                continue;
            }
            fail(error, "无法读取容器条目信息", code);
            result = -1;
            break;
        }
        int is_dir = 0;
        int is_reg = 0;
        uint64_t size = 0;
        afc_info_parse(info, &is_dir, &is_reg, &size);
        afc_dictionary_free(info);
        (void)size;
        if (is_dir) {
            if (afc_pull_dir_recursive(afc, heartbeat, remote_child, local_child, skipped_count, error) != 0) {
                result = -1;
                break;
            }
        } else if (is_reg) {
            int afc_code = AFC_E_SUCCESS;
            char *file_error = NULL;
            if (afc_read_file_to_local(afc, heartbeat, remote_child, local_child, &afc_code, &file_error) != 0) {
                // Skip protected/locked runtime files (e.g., Library/Caches or sockets) instead of aborting backup.
                if (afc_code == AFC_E_PERM_DENIED || afc_code == AFC_E_OBJECT_NOT_FOUND) {
                    free(file_error);
                    if (skipped_count) (*skipped_count)++;
                    continue;
                }
                if (error && !*error && file_error) *error = file_error;
                else free(file_error);
                result = -1;
                break;
            }
            free(file_error);
        } else {
            // Skip symbolic links, sockets, FIFOs, and other non-regular entries.
            if (skipped_count) (*skipped_count)++;
        }
    }
    if (entries) afc_dictionary_free(entries);
    return result;
}

static int afc_path_exists(afc_client_t afc, const char *path) {
    char **info = NULL;
    afc_error_t code = afc_get_file_info(afc, path, &info);
    if (info) afc_dictionary_free(info);
    return code == AFC_E_SUCCESS;
}

char *rs_container_list_json(const char *udid, const char *address, const char *bundle_id,
                             const char *relative_path, char **error) {
    char remote_path[PATH_MAX];
    if (normalize_doc_path(relative_path, 1, remote_path, sizeof(remote_path), error) != 0) return NULL;
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    char *json = NULL;
    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;
    char **entries = NULL;
    afc_error_t code = afc_read_directory(afc, remote_path, &entries);
    if (code != AFC_E_SUCCESS) {
        fail(error, "无法读取容器目录内容", code);
        goto cleanup;
    }
    plist_t array = plist_new_array();
    for (int i = 0; entries && entries[i]; i++) {
        if (!strcmp(entries[i], ".") || !strcmp(entries[i], "..")) continue;
        char child[PATH_MAX];
        if (snprintf(child, sizeof(child), "%s/%s", remote_path, entries[i]) >= (int)sizeof(child)) continue;
        char **info = NULL;
        int is_dir = 0;
        uint64_t size = 0;
        if (afc_get_file_info(afc, child, &info) == AFC_E_SUCCESS) {
            afc_info_parse(info, &is_dir, NULL, &size);
            afc_dictionary_free(info);
        }
        plist_t item = plist_new_dict();
        plist_dict_set_item(item, "name", plist_new_string(entries[i]));
        plist_dict_set_item(item, "isDirectory", plist_new_bool(is_dir));
        plist_dict_set_item(item, "size", plist_new_uint(size));
        plist_array_append_item(array, item);
    }
    if (entries) afc_dictionary_free(entries);
    json = json_string(array, error);
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return json;
}

int rs_container_read_file(const char *udid, const char *address, const char *bundle_id,
                           const char *relative_path, const char *local_path, char **error) {
    char remote_path[PATH_MAX];
    if (normalize_doc_path(relative_path, 0, remote_path, sizeof(remote_path), error) != 0) return -1;
    if (!local_path || !*local_path) { fail(error, "本地目标路径不能为空", -1); return -1; }
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    int result = -1;
    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;
    result = afc_read_file_to_local(afc, heartbeat, remote_path, local_path, NULL, error);
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return result;
}

int rs_container_pull_dir(const char *udid, const char *address, const char *bundle_id,
                          const char *relative_path, const char *local_dir, char **error) {
    char remote_path[PATH_MAX];
    if (normalize_doc_path(relative_path, 0, remote_path, sizeof(remote_path), error) != 0) return -1;
    if (!local_dir || !*local_dir) { fail(error, "本地备份目录不能为空", -1); return -1; }
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    int result = -1;
    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;
    int skipped = 0;
    if (afc_pull_dir_recursive(afc, heartbeat, remote_path, local_dir, &skipped, error) == 0) {
        result = skipped;
    }
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return result;
}

int rs_container_push_dir(const char *udid, const char *address, const char *bundle_id,
                          const char *local_dir, const char *relative_path, char **error) {
    char remote_path[PATH_MAX];
    if (normalize_doc_path(relative_path, 0, remote_path, sizeof(remote_path), error) != 0) return -1;
    if (!local_dir || !*local_dir) { fail(error, "待上传目录不能为空", -1); return -1; }
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    int result = -1;
    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;
    result = afc_push_dir_recursive(afc, heartbeat, local_dir, remote_path, error);
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return result;
}

int rs_container_replace_dir(const char *udid, const char *address, const char *bundle_id,
                             const char *local_dir, const char *staging_path,
                             const char *target_path, const char *backup_path, char **error) {
    char remote_staging[PATH_MAX];
    char remote_target[PATH_MAX];
    char remote_backup[PATH_MAX];
    if (normalize_doc_path(staging_path, 0, remote_staging, sizeof(remote_staging), error) != 0 ||
        normalize_doc_path(target_path, 0, remote_target, sizeof(remote_target), error) != 0 ||
        normalize_doc_path(backup_path, 0, remote_backup, sizeof(remote_backup), error) != 0)
        return -1;
    if (!local_dir || !*local_dir) { fail(error, "待上传目录不能为空", -1); return -1; }

    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    int result = -1;
    int moved_to_backup = 0;

    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;

    if (afc_path_exists(afc, remote_staging))
        afc_remove_path_and_contents(afc, remote_staging);
    if (afc_path_exists(afc, remote_backup))
        afc_remove_path_and_contents(afc, remote_backup);

    if (afc_push_dir_recursive(afc, heartbeat, local_dir, remote_staging, error) != 0) {
        afc_remove_path_and_contents(afc, remote_staging);
        goto cleanup;
    }

    if (afc_path_exists(afc, remote_target)) {
        afc_error_t code = afc_rename_path(afc, remote_target, remote_backup);
        if (code != AFC_E_SUCCESS) {
            afc_remove_path_and_contents(afc, remote_staging);
            if (error && !*error) {
                asprintf(error, "无法备份容器内原有目录「%s」（%d），已取消覆盖", remote_target, code);
            }
            goto cleanup;
        }
        moved_to_backup = 1;
    }

    afc_error_t swap_code = afc_rename_path(afc, remote_staging, remote_target);
    if (swap_code != AFC_E_SUCCESS) {
        if (moved_to_backup) {
            afc_rename_path(afc, remote_backup, remote_target);
        }
        afc_remove_path_and_contents(afc, remote_staging);
        if (error && !*error) {
            asprintf(error, "切换容器内目录「%s」失败（%d），已尽量恢复原版本", remote_target, swap_code);
        }
        goto cleanup;
    }

    if (moved_to_backup) {
        afc_remove_path_and_contents(afc, remote_backup);
    }
    result = 0;
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return result;
}

int rs_container_remove(const char *udid, const char *address, const char *bundle_id,
                        const char *relative_path, char **error) {
    char remote_path[PATH_MAX];
    if (normalize_doc_path(relative_path, 0, remote_path, sizeof(remote_path), error) != 0) return -1;
    idevice_t device = NULL;
    lockdownd_client_t lockdown = NULL;
    house_arrest_client_t house_arrest = NULL;
    afc_client_t afc = NULL;
    rs_network_heartbeat *heartbeat = NULL;
    int result = -1;
    if (open_container_afc(udid, address, bundle_id, &device, &lockdown, &house_arrest, &afc, &heartbeat, error) != 0)
        goto cleanup;
    if (!afc_path_exists(afc, remote_path)) {
        result = 0;
        goto cleanup;
    }
    afc_error_t code = afc_remove_path_and_contents(afc, remote_path);
    if (code != AFC_E_SUCCESS) {
        fail(error, "删除容器目录或文件失败", code);
        goto cleanup;
    }
    result = 0;
cleanup:
    close_container_afc(device, lockdown, house_arrest, afc, heartbeat);
    return result;
}
