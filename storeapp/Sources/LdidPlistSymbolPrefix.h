//
//  LdidPlistSymbolPrefix.h
//  StickStore (integrated store) — 9.5.9
//
//  Symbol-collision fix. Two different plist libraries
//  live in this target:
//    - the idevice Rust FFI (libidevice_ffi.a), whose
//      plist_t values are Rust PlistWrapper pointers, and
//    - ldid's vendored C libplist (Vendor/ldid/libplist-src,
//      compiled into this target since 9.4.8 for LdidSigner),
//      whose plist_t values are C cnary nodes.
//  Both export the same 97 plist_* C symbols. Because the
//  C sources are compiled into the target itself, every
//  plist_* reference from Swift bound to the C libplist
//  implementation — so DeviceLink handed Rust wrapper
//  pointers to C functions that read them as cnary nodes.
//  That type confusion is the on-device crash in
//  installedApps() (plist_to_bin -> serialize_plist ->
//  node_first_child, EXC_BAD_ACCESS at NULL+offset) and
//  deviceUDID() (plist_get_string_val) seen in the
//  9.5.3-9.5.7 crash logs (.ips). StikDebug never hits it:
//  it links only the Rust implementation.
//
//  This header is set as GCC_PREFIX_HEADER for the whole
//  target, which in practice covers exactly the two
//  C-family translation units that must keep using the
//  C library: the libplist sources themselves and
//  LdidSigner.mm (which #includes ldid.cpp). It renames
//  every public C libplist function to an acp_ldid_
//  prefixed symbol — declarations, definitions and call
//  sites rename consistently — so the unprefixed plist_*
//  names remain available for the Rust FFI, which is
//  what Swift (DeviceLink) and the idevice handles use.
//  Swift sources are unaffected (prefix headers do not
//  apply to Swift), and lookup2.c uses no plist symbols.
//

#pragma once

#define plist_access_path acp_ldid_plist_access_path
#define plist_access_pathv acp_ldid_plist_access_pathv
#define plist_array_append_item acp_ldid_plist_array_append_item
#define plist_array_free_iter acp_ldid_plist_array_free_iter
#define plist_array_get_item acp_ldid_plist_array_get_item
#define plist_array_get_item_index acp_ldid_plist_array_get_item_index
#define plist_array_get_size acp_ldid_plist_array_get_size
#define plist_array_insert_item acp_ldid_plist_array_insert_item
#define plist_array_item_remove acp_ldid_plist_array_item_remove
#define plist_array_new_iter acp_ldid_plist_array_new_iter
#define plist_array_next_item acp_ldid_plist_array_next_item
#define plist_array_remove_item acp_ldid_plist_array_remove_item
#define plist_array_set_item acp_ldid_plist_array_set_item
#define plist_bool_val_is_true acp_ldid_plist_bool_val_is_true
#define plist_compare_node_value acp_ldid_plist_compare_node_value
#define plist_copy acp_ldid_plist_copy
#define plist_data_val_compare acp_ldid_plist_data_val_compare
#define plist_data_val_compare_with_size acp_ldid_plist_data_val_compare_with_size
#define plist_data_val_contains acp_ldid_plist_data_val_contains
#define plist_date_val_compare acp_ldid_plist_date_val_compare
#define plist_dict_copy_bool acp_ldid_plist_dict_copy_bool
#define plist_dict_copy_data acp_ldid_plist_dict_copy_data
#define plist_dict_copy_int acp_ldid_plist_dict_copy_int
#define plist_dict_copy_item acp_ldid_plist_dict_copy_item
#define plist_dict_copy_string acp_ldid_plist_dict_copy_string
#define plist_dict_copy_uint acp_ldid_plist_dict_copy_uint
#define plist_dict_free_iter acp_ldid_plist_dict_free_iter
#define plist_dict_get_bool acp_ldid_plist_dict_get_bool
#define plist_dict_get_int acp_ldid_plist_dict_get_int
#define plist_dict_get_item acp_ldid_plist_dict_get_item
#define plist_dict_get_item_key acp_ldid_plist_dict_get_item_key
#define plist_dict_get_size acp_ldid_plist_dict_get_size
#define plist_dict_get_uint acp_ldid_plist_dict_get_uint
#define plist_dict_item_get_key acp_ldid_plist_dict_item_get_key
#define plist_dict_merge acp_ldid_plist_dict_merge
#define plist_dict_new_iter acp_ldid_plist_dict_new_iter
#define plist_dict_next_item acp_ldid_plist_dict_next_item
#define plist_dict_remove_item acp_ldid_plist_dict_remove_item
#define plist_dict_set_item acp_ldid_plist_dict_set_item
#define plist_free acp_ldid_plist_free
#define plist_from_bin acp_ldid_plist_from_bin
#define plist_from_json acp_ldid_plist_from_json
#define plist_from_memory acp_ldid_plist_from_memory
#define plist_from_openstep acp_ldid_plist_from_openstep
#define plist_from_xml acp_ldid_plist_from_xml
#define plist_get_bool_val acp_ldid_plist_get_bool_val
#define plist_get_data_ptr acp_ldid_plist_get_data_ptr
#define plist_get_data_val acp_ldid_plist_get_data_val
#define plist_get_date_val acp_ldid_plist_get_date_val
#define plist_get_int_val acp_ldid_plist_get_int_val
#define plist_get_key_val acp_ldid_plist_get_key_val
#define plist_get_node_type acp_ldid_plist_get_node_type
#define plist_get_parent acp_ldid_plist_get_parent
#define plist_get_real_val acp_ldid_plist_get_real_val
#define plist_get_string_ptr acp_ldid_plist_get_string_ptr
#define plist_get_string_val acp_ldid_plist_get_string_val
#define plist_get_uid_val acp_ldid_plist_get_uid_val
#define plist_get_uint_val acp_ldid_plist_get_uint_val
#define plist_get_unix_date_val acp_ldid_plist_get_unix_date_val
#define plist_int_val_compare acp_ldid_plist_int_val_compare
#define plist_int_val_is_negative acp_ldid_plist_int_val_is_negative
#define plist_is_binary acp_ldid_plist_is_binary
#define plist_key_val_compare acp_ldid_plist_key_val_compare
#define plist_key_val_compare_with_size acp_ldid_plist_key_val_compare_with_size
#define plist_key_val_contains acp_ldid_plist_key_val_contains
#define plist_mem_free acp_ldid_plist_mem_free
#define plist_new_array acp_ldid_plist_new_array
#define plist_new_bool acp_ldid_plist_new_bool
#define plist_new_data acp_ldid_plist_new_data
#define plist_new_date acp_ldid_plist_new_date
#define plist_new_dict acp_ldid_plist_new_dict
#define plist_new_int acp_ldid_plist_new_int
#define plist_new_null acp_ldid_plist_new_null
#define plist_new_real acp_ldid_plist_new_real
#define plist_new_string acp_ldid_plist_new_string
#define plist_new_uid acp_ldid_plist_new_uid
#define plist_new_uint acp_ldid_plist_new_uint
#define plist_new_unix_date acp_ldid_plist_new_unix_date
#define plist_print acp_ldid_plist_print
#define plist_read_from_file acp_ldid_plist_read_from_file
#define plist_real_val_compare acp_ldid_plist_real_val_compare
#define plist_set_bool_val acp_ldid_plist_set_bool_val
#define plist_set_data_val acp_ldid_plist_set_data_val
#define plist_set_date_val acp_ldid_plist_set_date_val
#define plist_set_debug acp_ldid_plist_set_debug
#define plist_set_int_val acp_ldid_plist_set_int_val
#define plist_set_key_val acp_ldid_plist_set_key_val
#define plist_set_real_val acp_ldid_plist_set_real_val
#define plist_set_string_val acp_ldid_plist_set_string_val
#define plist_set_uid_val acp_ldid_plist_set_uid_val
#define plist_set_uint_val acp_ldid_plist_set_uint_val
#define plist_set_unix_date_val acp_ldid_plist_set_unix_date_val
#define plist_sort acp_ldid_plist_sort
#define plist_string_val_compare acp_ldid_plist_string_val_compare
#define plist_string_val_compare_with_size acp_ldid_plist_string_val_compare_with_size
#define plist_string_val_contains acp_ldid_plist_string_val_contains
#define plist_to_bin acp_ldid_plist_to_bin
#define plist_to_json acp_ldid_plist_to_json
#define plist_to_json_with_options acp_ldid_plist_to_json_with_options
#define plist_to_openstep acp_ldid_plist_to_openstep
#define plist_to_openstep_with_options acp_ldid_plist_to_openstep_with_options
#define plist_to_xml acp_ldid_plist_to_xml
#define plist_uid_val_compare acp_ldid_plist_uid_val_compare
#define plist_uint_val_compare acp_ldid_plist_uint_val_compare
#define plist_unix_date_val_compare acp_ldid_plist_unix_date_val_compare
#define plist_write_to_file acp_ldid_plist_write_to_file
#define plist_write_to_stream acp_ldid_plist_write_to_stream
#define plist_write_to_string acp_ldid_plist_write_to_string
