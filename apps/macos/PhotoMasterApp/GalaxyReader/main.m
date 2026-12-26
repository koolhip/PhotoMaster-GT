// One uncached MTP session per comparison window. Only object handles cross
// stdin. Never interpret device names as commands, local paths or URLs.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <libmtp.h>
#include <unistd.h>

static FILE *output;
static void emit(NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    if (!data || fwrite(data.bytes, 1, data.length, output) != data.length ||
        fputc('\n', output) == EOF || fflush(output)) exit(2);
}

typedef struct {
    CC_SHA256_CTX hash;
    uint64_t count;
    BOOL forward;
} Stream;

static uint16_t consume(void *params, void *context, uint32_t length,
                        unsigned char *bytes, uint32_t *written) {
    Stream *stream = context;
    if (stream->forward && length) {
        @autoreleasepool {
            emit(@{@"kind":@"bytes", @"size":@(length)});
            if (fwrite(bytes, 1, length, output) != length || fflush(output)) return LIBMTP_HANDLER_RETURN_ERROR;
        }
    }
    CC_SHA256_Update(&stream->hash, bytes, length);
    stream->count += length;
    *written = length;
    return LIBMTP_HANDLER_RETURN_OK;
}

static int heartbeat(uint64_t count, uint64_t total, const void *context) {
    time_t *last = (time_t *)context;
    time_t now = time(NULL);
    if (*last != now) {
        *last = now;
        @autoreleasepool { emit(@{@"kind":@"progress", @"size":@(count)}); }
    }
    return 0;
}

static void finish(Stream stream) {
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(bytes, &stream.hash);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) [hex appendFormat:@"%02x", bytes[i]];
    emit(@{@"kind":@"digest", @"digest":hex, @"size":@(stream.count)});
}

static void digest(LIBMTP_mtpdevice_t *phone, uint32_t handle, BOOL forward) {
    Stream stream = {.forward = forward};
    time_t last = 0;
    CC_SHA256_Init(&stream.hash);
    if (LIBMTP_Get_File_To_Handler(phone, handle, consume, &stream, heartbeat, &last)) {
        emit(@{@"kind":@"unreadable"});
        return;
    }
    finish(stream);
}

// Fixed, read-only window. Its digest covers only this transfer and is never
// used as a whole-file identity. Short/unsupported reads require a full read.
enum { PrefixBytes = 192 * 1024 };
static void prefix(LIBMTP_mtpdevice_t *phone, uint32_t handle) {
    unsigned char *data = NULL;
    unsigned int size = 0;
    if (LIBMTP_GetPartialObject(phone, handle, 0, PrefixBytes, &data, &size) ||
        !data || size != PrefixBytes) {
        free(data);
        emit(@{@"kind":@"unreadable"});
        return;
    }
    Stream stream = {.forward = YES};
    uint32_t written = 0;
    CC_SHA256_Init(&stream.hash);
    uint16_t status = consume(NULL, &stream, size, data, &written);
    free(data);
    if (status != LIBMTP_HANDLER_RETURN_OK || written != size) exit(2);
    finish(stream);
}

static BOOL list(LIBMTP_mtpdevice_t *phone, uint32_t storage, uint32_t parent, BOOL handlesOnly) {
    uint32_t *handles = NULL;
    int count = LIBMTP_Get_Children(phone, storage, parent, &handles);
    if (count < 0 || count > 400000) { free(handles); return NO; }
    BOOL ok = YES;
    for (int i = 0; i < count; ++i) @autoreleasepool {
        if (handlesOnly) {
            emit(@{@"kind":@"handle", @"id":@(handles[i])});
            continue;
        }
        LIBMTP_file_t *file = LIBMTP_Get_Filemetadata(phone, handles[i]);
        if (!file) { ok = NO; break; }
        NSString *name = file->filename ? [NSString stringWithUTF8String:file->filename] : nil;
        ok = name.length && file->item_id == handles[i] && file->storage_id == storage &&
             (file->parent_id == parent || (parent == LIBMTP_FILES_AND_FOLDERS_ROOT && file->parent_id == 0));
        if (ok) emit(@{@"kind":file->filetype == LIBMTP_FILETYPE_FOLDER ? @"folder" : @"file",
                       @"name":name, @"id":@(file->item_id), @"size":@(file->filesize)});
        LIBMTP_destroy_file_t(file);
        if (!ok) break;
    }
    free(handles);
    if (ok) emit(@{@"kind":@"end"});
    return ok;
}

static void run(void) {
    LIBMTP_Init();
    LIBMTP_raw_device_t *devices = NULL;
    int count = 0, index = -1;
    if (LIBMTP_Detect_Raw_Devices(&devices, &count) == LIBMTP_ERROR_NONE) {
        for (int i = 0; i < count; ++i) {
            if (devices[i].device_entry.vendor_id != 0x04e8) continue;
            if (index >= 0) { index = -2; break; }
            index = i;
        }
    }
    LIBMTP_mtpdevice_t *phone = index < 0 ? NULL : LIBMTP_Open_Raw_Device_Uncached(&devices[index]);
    free(devices);
    if (!phone || !phone->storage) {
        emit(@{@"kind":index == -2 ? @"multiple" : @"offline"});
        if (phone) LIBMTP_Release_Device(phone);
        return;
    }
    char *model = LIBMTP_Get_Modelname(phone);
    BOOL partial = LIBMTP_Check_Capability(phone, LIBMTP_DEVICECAP_GetPartialObject);
    emit(@{@"kind":@"phone", @"name":(model ? [NSString stringWithUTF8String:model] : nil) ?: @"Galaxy",
           @"prefixBytes":@(partial ? PrefixBytes : 0)});
    free(model);
    for (LIBMTP_devicestorage_t *s = phone->storage; s; s = s->next) {
        NSString *name = s->StorageDescription ? [NSString stringWithUTF8String:s->StorageDescription] : nil;
        emit(@{@"kind":@"storage", @"id":@(s->id), @"name":name ?: [NSString stringWithFormat:@"#%u",s->id]});
    }
    emit(@{@"kind":@"end"});
    char command[80], op;
    uint32_t storage, handle;
    while (fgets(command, sizeof(command), stdin)) @autoreleasepool {
        LIBMTP_Clear_Errorstack(phone);
        if (sscanf(command, "%c %u %u", &op, &storage, &handle) != 3 || !storage || !handle) break;
        if (op == 'H' || op == 'R') digest(phone, handle, op == 'R');
        else if (op == 'P' && partial) prefix(phone, handle);
        else if ((op != 'L' && op != 'V') || !list(phone, storage, handle, op == 'V')) {
            emit(@{@"kind":@"failed"});
            break;
        }
    }
    LIBMTP_Release_Device(phone);
}

int main(void) {
    @autoreleasepool {
        output = fdopen(dup(STDOUT_FILENO), "w");
        if (!output || dup2(STDERR_FILENO, STDOUT_FILENO) < 0) return 2;
        run();
    }
    return 0;
}
