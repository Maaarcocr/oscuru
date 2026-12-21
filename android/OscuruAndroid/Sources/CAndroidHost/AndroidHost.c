#include "AndroidHost.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#ifdef __ANDROID__
#include <jni.h>
#include <android/log.h>
#include <android/looper.h>
#include <sys/eventfd.h>

// Swift's side (OscuruAndroid/Bridge.swift).
extern void oscuru_swift_start(const char *root, const char *resources, const char *config);
extern void oscuru_swift_reply(int32_t id, const uint8_t *json, size_t length, const uint8_t *body, size_t bodyLength);
extern void oscuru_swift_request(int32_t id, const char *json);
extern void oscuru_swift_picture(int32_t id, const char *turn, double edge);
extern void oscuru_swift_let_go(void);

// libdispatch's hooks for a run loop that is not its own (as Core Foundation's on Linux): the main
// queue says it has work by its handle (an eventfd), and the host drains it on the main thread.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

static JavaVM *vm;
static jclass hostClass;
static jmethodID answeredMethod, changedMethod, picturedMethod, jpegMethod, decodeMethod, saveMethod, callMethod;

static JNIEnv *env_here(void) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {
        // Swift's worker threads: attached once, as daemons, and left attached.
        JavaVMAttachArgs args = {JNI_VERSION_1_6, "oscuru-swift", NULL};
        if ((*vm)->AttachCurrentThreadAsDaemon(vm, &env, &args) != JNI_OK) return NULL;
    }
    return env;
}

static int drain_main_queue(int fd, int events, void *data) {
    eventfd_t value;
    eventfd_read(fd, &value);
    _dispatch_main_queue_callback_4CF(NULL);
    return 1;
}

JNIEXPORT jint JNI_OnLoad(JavaVM *loaded, void *reserved) {
    vm = loaded;
    return JNI_VERSION_1_6;
}

JNIEXPORT void JNICALL Java_com_oscuru_app_Oscuru_start(JNIEnv *env, jclass cls, jstring root, jstring resources, jstring config) {
    hostClass = (*env)->NewGlobalRef(env, cls);
    answeredMethod = (*env)->GetStaticMethodID(env, cls, "answered", "(I[B)V");
    changedMethod = (*env)->GetStaticMethodID(env, cls, "changed", "()V");
    picturedMethod = (*env)->GetStaticMethodID(env, cls, "pictured", "(I[BII)V");
    jpegMethod = (*env)->GetStaticMethodID(env, cls, "jpeg", "([BIII)[B");
    decodeMethod = (*env)->GetStaticMethodID(env, cls, "decode", "(Ljava/lang/String;[I)[B");
    saveMethod = (*env)->GetStaticMethodID(env, cls, "save", "(Ljava/lang/String;)Z");
    callMethod = (*env)->GetStaticMethodID(env, cls, "call", "(I[B[B)V");
    // Swift's main actor is Android's main thread: the main queue is drained by its looper.
    ALooper *looper = ALooper_forThread();
    ALooper_addFd(looper, _dispatch_get_main_queue_handle_4CF(), ALOOPER_POLL_CALLBACK, ALOOPER_EVENT_INPUT, drain_main_queue, NULL);
    const char *r = (*env)->GetStringUTFChars(env, root, NULL);
    const char *s = (*env)->GetStringUTFChars(env, resources, NULL);
    const char *c = (*env)->GetStringUTFChars(env, config, NULL);
    oscuru_swift_start(r, s, c);
    (*env)->ReleaseStringUTFChars(env, root, r);
    (*env)->ReleaseStringUTFChars(env, resources, s);
    (*env)->ReleaseStringUTFChars(env, config, c);
}

JNIEXPORT void JNICALL Java_com_oscuru_app_Oscuru_reply(JNIEnv *env, jclass cls, jint id, jbyteArray json, jbyteArray body) {
    jsize length = (*env)->GetArrayLength(env, json);
    jbyte *text = (*env)->GetByteArrayElements(env, json, NULL);
    jbyte *bytes = body ? (*env)->GetByteArrayElements(env, body, NULL) : NULL;
    jsize bodyLength = body ? (*env)->GetArrayLength(env, body) : 0;
    oscuru_swift_reply(id, (const uint8_t *)text, (size_t)length, (const uint8_t *)bytes, (size_t)bodyLength);
    if (bytes) (*env)->ReleaseByteArrayElements(env, body, bytes, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, json, text, JNI_ABORT);
}

JNIEXPORT void JNICALL Java_com_oscuru_app_Oscuru_request(JNIEnv *env, jclass cls, jint id, jbyteArray json) {
    jsize length = (*env)->GetArrayLength(env, json);
    char *text = malloc((size_t)length + 1);
    (*env)->GetByteArrayRegion(env, json, 0, length, (jbyte *)text);
    text[length] = 0;
    oscuru_swift_request(id, text);
    free(text);
}

JNIEXPORT void JNICALL Java_com_oscuru_app_Oscuru_picture(JNIEnv *env, jclass cls, jint id, jstring turn, jdouble edge) {
    const char *t = (*env)->GetStringUTFChars(env, turn, NULL);
    oscuru_swift_picture(id, t, edge);
    (*env)->ReleaseStringUTFChars(env, turn, t);
}

JNIEXPORT void JNICALL Java_com_oscuru_app_Oscuru_letGo(JNIEnv *env, jclass cls) {
    oscuru_swift_let_go();
}

void oscuru_host_answer(int32_t id, const char *json, size_t length) {
    JNIEnv *env = env_here();
    if (!env) return;
    jbyteArray bytes = (*env)->NewByteArray(env, (jsize)length);
    (*env)->SetByteArrayRegion(env, bytes, 0, (jsize)length, (const jbyte *)json);
    (*env)->CallStaticVoidMethod(env, hostClass, answeredMethod, id, bytes);
    (*env)->DeleteLocalRef(env, bytes);
}

void oscuru_host_changed(void) {
    JNIEnv *env = env_here();
    if (env) (*env)->CallStaticVoidMethod(env, hostClass, changedMethod);
}

void oscuru_host_picture(int32_t id, const uint8_t *rgba, int32_t width, int32_t height) {
    JNIEnv *env = env_here();
    if (!env) return;
    jbyteArray bytes = NULL;
    if (rgba) {
        jsize length = width * height * 4;
        bytes = (*env)->NewByteArray(env, length);
        (*env)->SetByteArrayRegion(env, bytes, 0, length, (const jbyte *)rgba);
    }
    (*env)->CallStaticVoidMethod(env, hostClass, picturedMethod, id, bytes, width, height);
    if (bytes) (*env)->DeleteLocalRef(env, bytes);
}

uint8_t *oscuru_host_jpeg(const uint8_t *rgba, int32_t width, int32_t height, int32_t quality, size_t *length) {
    JNIEnv *env = env_here();
    if (!env) return NULL;
    jsize size = width * height * 4;
    jbyteArray pixels = (*env)->NewByteArray(env, size);
    (*env)->SetByteArrayRegion(env, pixels, 0, size, (const jbyte *)rgba);
    jbyteArray encoded = (jbyteArray)(*env)->CallStaticObjectMethod(env, hostClass, jpegMethod, pixels, width, height, quality);
    (*env)->DeleteLocalRef(env, pixels);
    if (!encoded) return NULL;
    jsize n = (*env)->GetArrayLength(env, encoded);
    uint8_t *out = malloc((size_t)n);
    (*env)->GetByteArrayRegion(env, encoded, 0, n, (jbyte *)out);
    (*env)->DeleteLocalRef(env, encoded);
    *length = (size_t)n;
    return out;
}

uint16_t *oscuru_host_decode(const char *path, int32_t *width, int32_t *height) {
    JNIEnv *env = env_here();
    if (!env) return NULL;
    jstring file = (*env)->NewStringUTF(env, path);
    jintArray size = (*env)->NewIntArray(env, 2);
    jbyteArray pixels = (jbyteArray)(*env)->CallStaticObjectMethod(env, hostClass, decodeMethod, file, size);
    (*env)->DeleteLocalRef(env, file);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    uint16_t *out = NULL;
    if (pixels) {
        jint wh[2];
        (*env)->GetIntArrayRegion(env, size, 0, 2, wh);
        jsize n = (*env)->GetArrayLength(env, pixels);
        out = malloc((size_t)n);
        (*env)->GetByteArrayRegion(env, pixels, 0, n, (jbyte *)out);
        *width = wh[0];
        *height = wh[1];
        (*env)->DeleteLocalRef(env, pixels);
    }
    (*env)->DeleteLocalRef(env, size);
    return out;
}

int32_t oscuru_host_save(const char *path) {
    JNIEnv *env = env_here();
    if (!env) return 0;
    jstring file = (*env)->NewStringUTF(env, path);
    jboolean saved = (*env)->CallStaticBooleanMethod(env, hostClass, saveMethod, file);
    (*env)->DeleteLocalRef(env, file);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return 0;
    }
    return saved ? 1 : 0;
}

void oscuru_host_call(int32_t id, const char *json, size_t length, const uint8_t *body, size_t bodyLength) {
    JNIEnv *env = env_here();
    if (!env) return;
    jbyteArray text = (*env)->NewByteArray(env, (jsize)length);
    (*env)->SetByteArrayRegion(env, text, 0, (jsize)length, (const jbyte *)json);
    jbyteArray bytes = NULL;
    if (body) {
        bytes = (*env)->NewByteArray(env, (jsize)bodyLength);
        (*env)->SetByteArrayRegion(env, bytes, 0, (jsize)bodyLength, (const jbyte *)body);
    }
    (*env)->CallStaticVoidMethod(env, hostClass, callMethod, id, text, bytes);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    (*env)->DeleteLocalRef(env, text);
    if (bytes) (*env)->DeleteLocalRef(env, bytes);
}

void oscuru_host_log(const char *message) { __android_log_write(ANDROID_LOG_INFO, "Oscuru", message); }

#else

void oscuru_host_answer(int32_t id, const char *json, size_t length) {}
void oscuru_host_changed(void) {}
void oscuru_host_picture(int32_t id, const uint8_t *rgba, int32_t width, int32_t height) {}
uint8_t *oscuru_host_jpeg(const uint8_t *rgba, int32_t width, int32_t height, int32_t quality, size_t *length) { return NULL; }
uint16_t *oscuru_host_decode(const char *path, int32_t *width, int32_t *height) { return NULL; }
int32_t oscuru_host_save(const char *path) { return 0; }
void oscuru_host_call(int32_t id, const char *json, size_t length, const uint8_t *body, size_t bodyLength) {}
void oscuru_host_log(const char *message) { fprintf(stderr, "%s\n", message); }

#endif
