#include <hdf5.h>

// Swift cannot import function-like or expression macros such as H5T_NATIVE_DOUBLE
// (`(H5OPEN H5T_NATIVE_DOUBLE_g)`), so the few the reader needs are wrapped here.
// Each accessor goes through the macro, which calls H5open() on first use.

static inline hid_t rv_h5t_native_double(void) { return H5T_NATIVE_DOUBLE; }
static inline hid_t rv_h5t_c_s1(void) { return H5T_C_S1; }
static inline hid_t rv_h5p_file_access(void) { return H5P_FILE_ACCESS; }
static inline size_t rv_h5t_variable(void) { return H5T_VARIABLE; }
static inline unsigned rv_h5f_acc_rdonly(void) { return H5F_ACC_RDONLY; }

// Used by the tests to write synthetic ODIM files.
static inline unsigned rv_h5f_acc_trunc(void) { return H5F_ACC_TRUNC; }
static inline hid_t rv_h5p_dataset_create(void) { return H5P_DATASET_CREATE; }
static inline hid_t rv_h5t_native_uint8(void) { return H5T_NATIVE_UINT8; }
static inline hid_t rv_h5t_native_int8(void) { return H5T_NATIVE_INT8; }
static inline hid_t rv_h5t_native_uint16(void) { return H5T_NATIVE_UINT16; }
static inline hid_t rv_h5t_native_int32(void) { return H5T_NATIVE_INT32; }
static inline hid_t rv_h5t_native_uint32(void) { return H5T_NATIVE_UINT32; }
static inline hid_t rv_h5t_native_float(void) { return H5T_NATIVE_FLOAT; }
static inline hid_t rv_h5t_std_u8le(void) { return H5T_STD_U8LE; }
static inline hid_t rv_h5t_std_u16le(void) { return H5T_STD_U16LE; }
static inline hid_t rv_h5t_std_u16be(void) { return H5T_STD_U16BE; }
static inline hid_t rv_h5t_std_i8le(void) { return H5T_STD_I8LE; }
static inline hid_t rv_h5t_std_u32le(void) { return H5T_STD_U32LE; }
static inline hid_t rv_h5t_ieee_f32le(void) { return H5T_IEEE_F32LE; }
static inline hid_t rv_h5t_ieee_f64le(void) { return H5T_IEEE_F64LE; }
static inline hid_t rv_h5t_std_i32le(void) { return H5T_STD_I32LE; }

// Zero-copy, read-only file images for the core (memory) driver.
//
// By default H5Pset_file_image copies the caller's buffer into the property list, and opening the
// file copies it again into the driver. These callbacks hand the caller's buffer to every stage
// instead (as H5LTopen_file_image does with H5LT_FILE_IMAGE_DONT_COPY | DONT_RELEASE). The caller
// owns `rv_file_image` and the buffer and must keep both alive until the file and every property
// list holding it are closed. The image is never written: files are opened read-only.

typedef struct {
    void *bytes;
    size_t size;
} rv_file_image;

static inline void *rv_image_malloc(size_t size, H5FD_file_image_op_t op, void *udata) {
    rv_file_image *image = (rv_file_image *)udata;
    if (image == NULL || size != image->size) return NULL;
    switch (op) {
    case H5FD_FILE_IMAGE_OP_PROPERTY_LIST_SET:
    case H5FD_FILE_IMAGE_OP_PROPERTY_LIST_COPY:
    case H5FD_FILE_IMAGE_OP_FILE_OPEN:
        return image->bytes;
    default:
        return NULL;
    }
}

static inline void *rv_image_memcpy(void *dest, const void *src, size_t size, H5FD_file_image_op_t op,
                                    void *udata) {
    rv_file_image *image = (rv_file_image *)udata;
    (void)op;
    // Every stage shares the one buffer, so the only legal copy is onto itself.
    if (image == NULL || dest != image->bytes || src != image->bytes || size != image->size) return NULL;
    return dest;
}

static inline void *rv_image_realloc(void *ptr, size_t size, H5FD_file_image_op_t op, void *udata) {
    (void)ptr; (void)size; (void)op; (void)udata;
    return NULL;   // read-only: never resized
}

static inline herr_t rv_image_free(void *ptr, H5FD_file_image_op_t op, void *udata) {
    (void)ptr; (void)op; (void)udata;
    return 0;      // the caller owns the buffer
}

static inline void *rv_image_udata_copy(void *udata) { return udata; }
static inline herr_t rv_image_udata_free(void *udata) { (void)udata; return 0; }

/// Installs the zero-copy callbacks and `image` as the file image of `fapl`.
static inline herr_t rv_set_file_image_nocopy(hid_t fapl, rv_file_image *image) {
    H5FD_file_image_callbacks_t callbacks = {
        rv_image_malloc, rv_image_memcpy, rv_image_realloc, rv_image_free,
        rv_image_udata_copy, rv_image_udata_free, image
    };
    if (H5Pset_file_image_callbacks(fapl, &callbacks) < 0) return -1;
    return H5Pset_file_image(fapl, image->bytes, image->size);
}
