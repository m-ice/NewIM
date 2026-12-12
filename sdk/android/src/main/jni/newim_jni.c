#include <fcntl.h>
#include <jni.h>
#include <stdlib.h>

#include "newim_native.h"

static jint copy_bytes(JNIEnv *env, jbyteArray source, size_t limit,
                       uint8_t **destination, size_t *length) {
    if (source == NULL) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    jsize count = (*env)->GetArrayLength(env, source);
    if (count <= 0 || (size_t)count > limit) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    uint8_t *data = malloc((size_t)count);
    if (data == NULL) {
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    (*env)->GetByteArrayRegion(env, source, 0, count, (jbyte *)data);
    if ((*env)->ExceptionCheck(env)) {
        free(data);
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    *destination = data;
    *length = (size_t)count;
    return NEWIM_NATIVE_OK;
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_nativeAbiVersion(
    JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    return (jint)newim_native_abi_version();
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_closeOnExecFlag(
    JNIEnv *env, jclass type) {
    (void)env;
    (void)type;
    return O_CLOEXEC;
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_nativeOpen(
    JNIEnv *env, jclass type, jbyteArray path, jbyteArray account, jlongArray result) {
    (void)type;
    if (result == NULL || (*env)->GetArrayLength(env, result) != 1) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }

    uint8_t *root_bytes = NULL, *account_bytes = NULL;
    size_t root_length = 0, account_length = 0;
    newim_native_client handle = 0;
    jint status = copy_bytes(env, path, 4096, &root_bytes, &root_length);
    if (status == NEWIM_NATIVE_OK) {
        status = copy_bytes(env, account, 128, &account_bytes, &account_length);
    }
    if (status == NEWIM_NATIVE_OK) {
        status = newim_native_open(root_bytes, root_length, account_bytes, account_length, &handle);
    }
    free(root_bytes);
    free(account_bytes);
    if ((*env)->ExceptionCheck(env)) {
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    jlong local_handle = (jlong)handle;
    (*env)->SetLongArrayRegion(env, result, 0, 1, &local_handle);
    if ((*env)->ExceptionCheck(env) && handle != 0) {
        newim_native_close(handle);
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    return status;
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_nativeSubmit(
    JNIEnv *env, jclass type, jlong handle, jbyteArray event) {
    (void)type;
    uint8_t *bytes = NULL;
    size_t length = 0;
    jint status = copy_bytes(env, event, NEWIM_NATIVE_MAX_EVENT_BYTES, &bytes, &length);
    if (status == NEWIM_NATIVE_OK) {
        status = newim_native_submit((newim_native_client)handle, bytes, length);
    }
    free(bytes);
    return status;
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_nativeNext(
    JNIEnv *env, jclass type, jlong handle, jbyteArray output, jintArray result) {
    (void)type;
    if (result == NULL || (*env)->GetArrayLength(env, result) != 1) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    jsize capacity = output == NULL ? 0 : (*env)->GetArrayLength(env, output);
    if ((size_t)capacity > NEWIM_NATIVE_MAX_EVENT_BYTES) {
        return NEWIM_NATIVE_INVALID_INPUT;
    }
    uint8_t *bytes = capacity == 0 ? NULL : malloc((size_t)capacity);
    if (capacity != 0 && bytes == NULL) {
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    size_t size = 0;
    jint status = newim_native_next((newim_native_client)handle, bytes, (size_t)capacity, &size);
    if (size > NEWIM_NATIVE_MAX_EVENT_BYTES ||
        (status == NEWIM_NATIVE_OK && size > (size_t)capacity)) {
        free(bytes);
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    if (status == NEWIM_NATIVE_OK && size != 0) {
        (*env)->SetByteArrayRegion(env, output, 0, (jsize)size, (const jbyte *)bytes);
    }
    free(bytes);
    if ((*env)->ExceptionCheck(env)) {
        return NEWIM_NATIVE_INTERNAL_FAILURE;
    }
    jint required = (jint)size;
    (*env)->SetIntArrayRegion(env, result, 0, 1, &required);
    return (*env)->ExceptionCheck(env) ? NEWIM_NATIVE_INTERNAL_FAILURE : status;
}

JNIEXPORT jint JNICALL Java_io_newim_android_NativeBridge_nativeClose(
    JNIEnv *env, jclass type, jlong handle) {
    (void)env;
    (void)type;
    return newim_native_close((newim_native_client)handle);
}
