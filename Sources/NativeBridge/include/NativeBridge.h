#pragma once

// Returned strings belong to the caller and must be released with rs_free.
char *rs_devices_json(char **error);
char *rs_network_device_json(const char *udid, const char *address, char **error);
char *rs_local_anisette_json(char **error);
int rs_install(const char *udid, const char *address, const char *ipa_path, const char *bundle_id,
               const char *bundle_version, char **error);
char *rs_container_list_json(const char *udid, const char *address, const char *bundle_id,
                             const char *relative_path, char **error);
int rs_container_read_file(const char *udid, const char *address, const char *bundle_id,
                           const char *relative_path, const char *local_path, char **error);
int rs_container_pull_dir(const char *udid, const char *address, const char *bundle_id,
                          const char *relative_path, const char *local_dir, char **error);
int rs_container_push_dir(const char *udid, const char *address, const char *bundle_id,
                          const char *local_dir, const char *relative_path, char **error);
int rs_container_replace_dir(const char *udid, const char *address, const char *bundle_id,
                             const char *local_dir, const char *staging_path,
                             const char *target_path, const char *backup_path, char **error);
int rs_container_remove(const char *udid, const char *address, const char *bundle_id,
                        const char *relative_path, char **error);
void rs_free(void *pointer);
