#import "IPATools.h"
#import "ZSTheme.h"
#import "ZSAI.h"
#import "DemoEditorIcon.h"
#import "../Vendor/libarchive-headers/archive.h"
#import "../Vendor/libarchive-headers/archive_entry.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <CommonCrypto/CommonDigest.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <sys/stat.h>
#import <unistd.h>

// IPA Tools: inspect and modify an IPA entirely on device.
// The exported IPA is ad-hoc signed (placeholder CodeDirectory) so it can be
// re-signed by the user's own signer; no Apple certificate is involved.

// Arabic is the default UI language. English strings live next to the Arabic
// ones here (instead of only in the global translation map) so every IPA
// Tools string, including errors and dynamic messages, has a proper English
// form. The defaults key is the same one StudioLanguage uses.
static BOOL ZSIPEnglish(void) {
    return [[NSUserDefaults.standardUserDefaults stringForKey:@"StudioLanguage"] isEqualToString:@"en"];
}
static NSString *ZSIPLoc(NSString *arabic, NSString *english) {
    return ZSIPEnglish() ? english : arabic;
}
static UIImage *ZSIPDemoEditorIcon(void) {
    static UIImage *icon = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [[NSData alloc] initWithBase64EncodedString:ZSDemoEditorIconBase64
            options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        if (image) {
            UIGraphicsImageRenderer *renderer =
                [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(44, 44)];
            icon = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                [image drawInRect:CGRectMake(0, 0, 44, 44)];
            }];
        }
    });
    return icon;
}
// fraction is 0..1 (or <0 when unknown); done/total are byte counters when
// known (total == 0 means no byte counter).
typedef void (^ZSIPProgressBlock)(double fraction, unsigned long long done, unsigned long long total);

static NSError *ZSIPError(NSString *message) {
    return [NSError errorWithDomain:@"DemoStudio.IPATools" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: ZSIPLoc(@"خطأ غير معروف", @"Unknown error")}];
}
static BOOL ZSIPFail(NSError **error, NSString *message) {
    if (error) *error = ZSIPError(message);
    return NO;
}
static uint32_t ZSBE32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static void ZSWriteBE32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static NSString *ZSIPDocs(void) { return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; }
static NSString *ZSIPTrim(NSString *s) { return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @""; }

#pragma mark - Archive extraction / packaging

static NSString *ZSIPCleanPath(NSString *name) {
    if (!name.length || [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    name = [name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    if ([name hasPrefix:@"/"]) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *part in [name componentsSeparatedByString:@"/"]) {
        if ([part isEqualToString:@".."]) return nil;
        if (part.length && ![part isEqualToString:@"."]) [parts addObject:part];
    }
    return [parts componentsJoinedByString:@"/"];
}

static BOOL ZSIPSymlinkIsSafe(NSString *relative, NSString *target) {
    if (!target.length || target.isAbsolutePath) return NO;
    NSMutableArray *parts = [[relative.stringByDeletingLastPathComponent pathComponents] mutableCopy];
    if ([parts.firstObject isEqualToString:@"/"]) [parts removeObjectAtIndex:0];
    for (NSString *part in [target componentsSeparatedByString:@"/"]) {
        if (!part.length || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."]) {
            if (!parts.count) return NO;
            [parts removeLastObject];
        } else [parts addObject:part];
    }
    return YES;
}

static uint16_t ZSIPLE16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t ZSIPLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t ZSIPLE64(const uint8_t *p) {
    return (uint64_t)ZSIPLE32(p) | ((uint64_t)ZSIPLE32(p + 4) << 32);
}

// Sum of uncompressed entry sizes from the zip central directory, used as
// the denominator for import progress. Returns 0 when it cannot be known
// (not a plain zip, ZIP64 end record, truncated directory); callers then
// show a byte counter without a percentage.
static unsigned long long ZSIPZipUncompressedTotal(NSString *path) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return 0;
    unsigned long long total = 0;
    @try {
        unsigned long long size = [handle seekToEndOfFile];
        if (size < 22) return 0;
        NSUInteger tailLength = (NSUInteger)MIN(size, 22ULL + 65535ULL);
        [handle seekToFileOffset:size - tailLength];
        NSData *tail = [handle readDataOfLength:tailLength];
        if (tail.length != tailLength) return 0;
        const uint8_t *bytes = tail.bytes;
        NSInteger eocd = -1;
        for (NSInteger i = (NSInteger)tailLength - 22; i >= 0; i--) {
            if (bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 &&
                i + 22 + ZSIPLE16(bytes + i + 20) == (NSInteger)tailLength) { eocd = i; break; }
        }
        if (eocd < 0) return 0;
        uint32_t count = ZSIPLE16(bytes + eocd + 10);
        uint32_t directorySize = ZSIPLE32(bytes + eocd + 12);
        uint32_t directoryOffset = ZSIPLE32(bytes + eocd + 16);
        if (count == 0xFFFF || directorySize == 0xFFFFFFFF || directoryOffset == 0xFFFFFFFF) return 0;
        if ((unsigned long long)directoryOffset + directorySize > size) return 0;
        [handle seekToFileOffset:directoryOffset];
        NSData *directory = [handle readDataOfLength:directorySize];
        if (directory.length != directorySize) return 0;
        const uint8_t *dir = directory.bytes;
        NSUInteger offset = 0;
        for (uint32_t i = 0; i < count; i++) {
            if (offset + 46 > directory.length || ZSIPLE32(dir + offset) != 0x02014B50) return 0;
            uint64_t uncompressed = ZSIPLE32(dir + offset + 24);
            NSUInteger nameLength = ZSIPLE16(dir + offset + 28);
            NSUInteger extraLength = ZSIPLE16(dir + offset + 30);
            NSUInteger commentLength = ZSIPLE16(dir + offset + 32);
            NSUInteger entryLength = 46 + nameLength + extraLength + commentLength;
            if (offset + entryLength > directory.length) return 0;
            if (uncompressed == 0xFFFFFFFF) {
                // ZIP64 extra field: uncompressed size is its first value.
                uncompressed = 0;
                NSUInteger extra = offset + 46 + nameLength;
                NSUInteger extraEnd = extra + extraLength;
                while (extra + 4 <= extraEnd) {
                    uint16_t fieldID = ZSIPLE16(dir + extra);
                    uint16_t fieldSize = ZSIPLE16(dir + extra + 2);
                    if (extra + 4 + fieldSize > extraEnd) break;
                    if (fieldID == 0x0001 && fieldSize >= 8) {
                        uncompressed = ZSIPLE64(dir + extra + 4);
                        break;
                    }
                    extra += 4 + fieldSize;
                }
                if (!uncompressed) return 0;
            }
            total += uncompressed;
            offset += entryLength;
        }
    } @catch (NSException *exception) {
        total = 0;
    } @finally {
        [handle closeFile];
    }
    return total;
}

static BOOL ZSIPExtractIPA(NSString *input, NSString *destination, NSError **error,
                           ZSIPProgressBlock progress) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:destination]) return ZSIPFail(error, ZSIPLoc(@"مجلد العمل موجود مسبقاً", @"The work folder already exists"));
    if (![fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    struct archive *reader = archive_read_new();
    archive_read_support_filter_none(reader);
    archive_read_support_format_zip(reader);
    BOOL ok = YES;
    NSError *failure = nil;
    if (archive_read_open_filename(reader, input.fileSystemRepresentation, 65536) != ARCHIVE_OK) {
        ok = ZSIPFail(&failure, ZSIPLoc(@"تعذر فتح ملف IPA، قد يكون تالفاً", @"Could not open the IPA file; it may be corrupted"));
    }
    struct archive_entry *entry = NULL;
    int status = ARCHIVE_EOF;
    NSUInteger count = 0;
    unsigned long long total = 0;
    unsigned long long expectedTotal = progress ? ZSIPZipUncompressedTotal(input) : 0;
    if (progress) progress(expectedTotal ? 0 : -1, 0, expectedTotal);
    const unsigned long long maxTotal = 8ULL * 1024 * 1024 * 1024;
    while (ok && (status = archive_read_next_header(reader, &entry)) != ARCHIVE_EOF) {
        @autoreleasepool {
            if (status < ARCHIVE_WARN) { ok = ZSIPFail(&failure, ZSIPLoc(@"ملف IPA تالف أو غير مكتمل", @"The IPA file is corrupted or incomplete")); break; }
            if (++count > 100000) { ok = ZSIPFail(&failure, ZSIPLoc(@"عدد عناصر IPA كبير جداً", @"The IPA contains too many items")); break; }
            const char *raw = archive_entry_pathname_utf8(entry);
            if (!raw) raw = archive_entry_pathname(entry);
            NSString *name = raw ? [NSString stringWithUTF8String:raw] : nil;
            NSString *relative = ZSIPCleanPath(name);
            if (!relative) { ok = ZSIPFail(&failure, ZSIPLoc(@"يحتوي IPA على مسار غير صالح", @"The IPA contains an invalid path")); break; }
            if (!relative.length) { archive_read_data_skip(reader); continue; }
            for (NSString *part in relative.pathComponents) {
                if ([part isEqualToString:@"__MACOSX"] || [part hasPrefix:@"._"]) { relative = nil; break; }
            }
            if (!relative) { archive_read_data_skip(reader); continue; }
            NSString *target = [destination stringByAppendingPathComponent:relative];
            mode_t type = archive_entry_filetype(entry);
            const char *linkRaw = archive_entry_symlink(entry);
            if (type == AE_IFDIR) {
                if (![fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:&failure]) ok = NO;
                continue;
            }
            if (![fm createDirectoryAtPath:target.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:&failure]) { ok = NO; break; }
            if (type == AE_IFLNK && linkRaw) {
                NSString *linkTarget = [NSString stringWithUTF8String:linkRaw];
                if (!ZSIPSymlinkIsSafe(relative, linkTarget)) { archive_read_data_skip(reader); continue; }
                [fm removeItemAtPath:target error:nil];
                if (symlink(linkTarget.fileSystemRepresentation, target.fileSystemRepresentation) != 0) {
                    ok = ZSIPFail(&failure, ZSIPLoc(@"تعذر إنشاء رابط رمزي داخل IPA", @"Could not create a symbolic link inside the IPA"));
                }
                continue;
            }
            if (type != AE_IFREG) { archive_read_data_skip(reader); continue; }
            la_int64_t declared = archive_entry_size(entry);
            if (declared > 0 && (unsigned long long)declared > maxTotal - total) {
                ok = ZSIPFail(&failure, ZSIPLoc(@"حجم IPA بعد فك الضغط كبير جداً", @"The IPA is too large when extracted")); break;
            }
            FILE *out = fopen(target.fileSystemRepresentation, "wb");
            if (!out) { ok = ZSIPFail(&failure, ZSIPLoc(@"تعذر إنشاء ملف أثناء فك IPA، تحقق من مساحة التخزين", @"Could not create a file while extracting the IPA; check available storage")); break; }
            char buffer[65536];
            la_ssize_t length;
            while ((length = archive_read_data(reader, buffer, sizeof(buffer))) > 0) {
                total += (unsigned long long)length;
                if (progress) {
                    double fraction = expectedTotal
                        ? MIN((double)total / (double)expectedTotal, 1.0) : -1;
                    progress(fraction, total, expectedTotal);
                }
                if (total > maxTotal || fwrite(buffer, 1, (size_t)length, out) != (size_t)length) {
                    ok = ZSIPFail(&failure, ZSIPLoc(@"تعذر كتابة ملفات IPA، تحقق من مساحة التخزين", @"Could not write IPA files; check available storage"));
                    break;
                }
            }
            if (length < 0 && ok) ok = ZSIPFail(&failure, ZSIPLoc(@"ملف IPA تالف أو غير مكتمل", @"The IPA file is corrupted or incomplete"));
            if (fclose(out) != 0 && ok) ok = ZSIPFail(&failure, ZSIPLoc(@"تعذر حفظ ملفات IPA", @"Could not save the IPA files"));
            if (ok) {
                mode_t perm = archive_entry_perm(entry);
                chmod(target.fileSystemRepresentation, (perm & 0111) ? 0755 : 0644);
            }
        }
    }
    archive_read_free(reader);
    if (ok && progress) progress(1.0, total, expectedTotal ?: total);
    if (!ok) {
        [fm removeItemAtPath:destination error:nil];
        if (error) *error = failure;
    }
    return ok;
}

static BOOL ZSIPWriteIPA(NSString *root, NSString *output, NSError **error,
                         ZSIPProgressBlock progress) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:output.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:output error:nil];
    struct archive *writer = archive_write_new();
    archive_write_set_format_zip(writer);
    archive_write_set_options(writer, "compression=deflate,compression-level=6");
    BOOL ok = archive_write_open_filename(writer, output.fileSystemRepresentation) == ARCHIVE_OK;
    unsigned long long expectedTotal = 0;
    unsigned long long writtenTotal = 0;
    if (progress) {
        NSDirectoryEnumerator *sizing = [fm enumeratorAtPath:root];
        NSString *sized;
        while ((sized = [sizing nextObject])) {
            struct stat sizedStat;
            NSString *full = [root stringByAppendingPathComponent:sized];
            if (lstat(full.fileSystemRepresentation, &sizedStat) == 0 && S_ISREG(sizedStat.st_mode))
                expectedTotal += (unsigned long long)sizedStat.st_size;
        }
        progress(expectedTotal ? 0 : -1, 0, expectedTotal);
    }
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:root];
    NSString *relative;
    while (ok && (relative = [enumerator nextObject])) {
        @autoreleasepool {
            NSString *full = [root stringByAppendingPathComponent:relative];
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) != 0) continue;
            struct archive_entry *entry = archive_entry_new();
            archive_entry_set_pathname(entry, relative.UTF8String);
            archive_entry_set_mtime(entry, st.st_mtime, 0);
            if (S_ISLNK(st.st_mode)) {
                char linkBuffer[4096];
                ssize_t n = readlink(full.fileSystemRepresentation, linkBuffer, sizeof(linkBuffer) - 1);
                if (n <= 0) { archive_entry_free(entry); continue; }
                linkBuffer[n] = 0;
                archive_entry_set_filetype(entry, AE_IFLNK);
                archive_entry_set_symlink(entry, linkBuffer);
                archive_entry_set_perm(entry, 0777);
                ok = archive_write_header(writer, entry) == ARCHIVE_OK;
            } else if (S_ISREG(st.st_mode)) {
                archive_entry_set_filetype(entry, AE_IFREG);
                archive_entry_set_perm(entry, (st.st_mode & 0111) ? 0755 : 0644);
                archive_entry_set_size(entry, st.st_size);
                ok = archive_write_header(writer, entry) == ARCHIVE_OK;
                if (ok) {
                    FILE *in = fopen(full.fileSystemRepresentation, "rb");
                    if (!in) ok = NO;
                    char buffer[65536];
                    size_t length;
                    while (ok && (length = fread(buffer, 1, sizeof(buffer), in)) > 0) {
                        ok = archive_write_data(writer, buffer, length) == (la_ssize_t)length;
                        if (ok && progress) {
                            writtenTotal += length;
                            double fraction = expectedTotal
                                ? MIN((double)writtenTotal / (double)expectedTotal, 1.0) : -1;
                            progress(fraction, writtenTotal, expectedTotal);
                        }
                    }
                    if (in) fclose(in);
                }
            } else {
                archive_entry_free(entry);
                continue;
            }
            archive_entry_free(entry);
        }
    }
    if (archive_write_close(writer) != ARCHIVE_OK) ok = NO;
    archive_write_free(writer);
    if (ok && progress) progress(1.0, writtenTotal, expectedTotal ?: writtenTotal);
    if (!ok) {
        [fm removeItemAtPath:output error:nil];
        return ZSIPFail(error, ZSIPLoc(@"تعذر تغليف IPA المعدّل، تحقق من مساحة التخزين", @"Could not package the modified IPA; check available storage"));
    }
    return YES;
}

#pragma mark - Mach-O helpers

typedef struct {
    NSUInteger offset;
    NSUInteger size;
    cpu_type_t cputype;
    cpu_subtype_t cpusubtype;
    uint32_t align;
} ZSIPSlice;

static BOOL ZSIPParseSlices(NSData *data, NSMutableArray<NSValue *> *slices, NSError **error) {
    if (data.length < 4) return ZSIPFail(error, ZSIPLoc(@"ملف Mach-O ناقص", @"The Mach-O file is truncated"));
    const uint8_t *bytes = data.bytes;
    uint32_t magicBE = ZSBE32(bytes);
    if (magicBE == FAT_MAGIC || magicBE == FAT_CIGAM) {
        if (data.length < sizeof(struct fat_header)) return ZSIPFail(error, ZSIPLoc(@"ترويسة Mach-O تالفة", @"The Mach-O header is corrupted"));
        uint32_t count = ZSBE32(bytes + 4);
        if (count == 0 || count > 16) return ZSIPFail(error, ZSIPLoc(@"عدد شرائح Mach-O غير صالح", @"Invalid number of Mach-O slices"));
        NSUInteger entrySize = sizeof(struct fat_arch);
        if (data.length < sizeof(struct fat_header) + count * entrySize) return ZSIPFail(error, ZSIPLoc(@"ترويسة Mach-O تالفة", @"The Mach-O header is corrupted"));
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *p = bytes + sizeof(struct fat_header) + i * entrySize;
            ZSIPSlice slice;
            slice.cputype = (cpu_type_t)ZSBE32(p);
            slice.cpusubtype = (cpu_subtype_t)ZSBE32(p + 4);
            slice.offset = ZSBE32(p + 8);
            slice.size = ZSBE32(p + 12);
            slice.align = ZSBE32(p + 16);
            if (slice.offset > data.length || slice.size > data.length - slice.offset)
                return ZSIPFail(error, ZSIPLoc(@"شريحة Mach-O خارج حدود الملف", @"A Mach-O slice lies outside the file bounds"));
            [slices addObject:[NSValue valueWithBytes:&slice objCType:@encode(ZSIPSlice)]];
        }
        return YES;
    }
    if (magicBE == FAT_MAGIC_64 || magicBE == FAT_CIGAM_64) {
        if (data.length < sizeof(struct fat_header)) return ZSIPFail(error, ZSIPLoc(@"ترويسة Mach-O تالفة", @"The Mach-O header is corrupted"));
        uint32_t count = ZSBE32(bytes + 4);
        if (count == 0 || count > 16 ||
            data.length < sizeof(struct fat_header) + count * sizeof(struct fat_arch_64))
            return ZSIPFail(error, ZSIPLoc(@"ترويسة Mach-O تالفة", @"The Mach-O header is corrupted"));
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *p = bytes + sizeof(struct fat_header) + i * sizeof(struct fat_arch_64);
            ZSIPSlice slice;
            slice.cputype = (cpu_type_t)ZSBE32(p);
            slice.cpusubtype = (cpu_subtype_t)ZSBE32(p + 4);
            slice.offset = ((uint64_t)ZSBE32(p + 8) << 32) | ZSBE32(p + 12);
            slice.size = ((uint64_t)ZSBE32(p + 16) << 32) | ZSBE32(p + 20);
            slice.align = ZSBE32(p + 24);
            if (slice.offset > data.length || slice.size > data.length - slice.offset)
                return ZSIPFail(error, ZSIPLoc(@"شريحة Mach-O خارج حدود الملف", @"A Mach-O slice lies outside the file bounds"));
            [slices addObject:[NSValue valueWithBytes:&slice objCType:@encode(ZSIPSlice)]];
        }
        return YES;
    }
    struct mach_header_64 header;
    if (data.length < sizeof(header)) return ZSIPFail(error, ZSIPLoc(@"ملف Mach-O ناقص", @"The Mach-O file is truncated"));
    memcpy(&header, bytes, sizeof(header));
    if (header.magic != MH_MAGIC_64) return ZSIPFail(error, ZSIPLoc(@"الملف ليس Mach-O ‏64 بت", @"The file is not a 64-bit Mach-O"));
    ZSIPSlice slice = {0, data.length, header.cputype, header.cpusubtype, 14};
    [slices addObject:[NSValue valueWithBytes:&slice objCType:@encode(ZSIPSlice)]];
    return YES;
}

static BOOL ZSIPIsARM64Slice(NSData *sliceData, uint32_t *filetype) {
    if (sliceData.length < sizeof(struct mach_header_64)) return NO;
    struct mach_header_64 header;
    memcpy(&header, sliceData.bytes, sizeof(header));
    if (header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64) return NO;
    if (filetype) *filetype = header.filetype;
    return YES;
}

// Apply a transform to every arm64 slice; rebuilds fat binaries when needed.
static BOOL ZSIPTransformMachO(NSString *path,
                               BOOL (^transform)(NSMutableData *slice, NSError **error),
                               NSError **error) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return ZSIPFail(error, ZSIPLoc(@"تعذر قراءة الملف التنفيذي", @"Could not read the executable"));
    NSMutableArray<NSValue *> *slices = [NSMutableArray array];
    if (!ZSIPParseSlices(data, slices, error)) return NO;
    BOOL isFat = slices.count > 1 ||
        (data.length >= 4 && (ZSBE32(data.bytes) == FAT_MAGIC || ZSBE32(data.bytes) == FAT_MAGIC_64));
    NSMutableArray<NSData *> *outputs = [NSMutableArray array];
    NSMutableArray<NSValue *> *metas = [NSMutableArray array];
    BOOL touched = NO;
    for (NSValue *value in slices) {
        ZSIPSlice slice;
        [value getValue:&slice];
        NSMutableData *sliceData = [[data subdataWithRange:NSMakeRange(slice.offset, slice.size)] mutableCopy];
        if (ZSIPIsARM64Slice(sliceData, NULL)) {
            NSError *sliceError = nil;
            if (!transform(sliceData, &sliceError)) {
                if (error) *error = sliceError;
                return NO;
            }
            touched = YES;
        }
        [outputs addObject:sliceData];
        [metas addObject:value];
    }
    if (!touched) return ZSIPFail(error, ZSIPLoc(@"لا توجد شريحة arm64 في الملف", @"The file has no arm64 slice"));
    NSMutableData *result;
    if (!isFat) {
        result = [outputs.firstObject mutableCopy];
    } else {
        result = [NSMutableData data];
        uint8_t header[8];
        ZSWriteBE32(header, FAT_MAGIC);
        ZSWriteBE32(header + 4, (uint32_t)outputs.count);
        [result appendBytes:header length:8];
        NSUInteger entriesOffset = result.length;
        [result increaseLengthBy:outputs.count * sizeof(struct fat_arch)];
        for (NSUInteger i = 0; i < outputs.count; i++) {
            ZSIPSlice slice;
            [metas[i] getValue:&slice];
            uint32_t align = MIN(MAX(slice.align, 12U), 16U);
            NSUInteger alignment = 1ULL << align;
            NSUInteger offset = (result.length + alignment - 1) & ~(alignment - 1);
            [result increaseLengthBy:offset - result.length];
            uint8_t *entry = result.mutableBytes + entriesOffset + i * sizeof(struct fat_arch);
            ZSWriteBE32(entry, (uint32_t)slice.cputype);
            ZSWriteBE32(entry + 4, (uint32_t)slice.cpusubtype);
            ZSWriteBE32(entry + 8, (uint32_t)offset);
            ZSWriteBE32(entry + 12, (uint32_t)[outputs[i] length]);
            ZSWriteBE32(entry + 16, align);
            [result appendData:outputs[i]];
        }
    }
    NSError *writeError = nil;
    if (![result writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = writeError;
        return NO;
    }
    chmod(path.fileSystemRepresentation, 0755);
    return YES;
}

static NSArray<NSDictionary *> *ZSIPLoadCommands(NSData *slice) {
    NSMutableArray *commands = [NSMutableArray array];
    if (slice.length < sizeof(struct mach_header_64)) return commands;
    struct mach_header_64 header;
    memcpy(&header, slice.bytes, sizeof(header));
    if (header.magic != MH_MAGIC_64) return commands;
    const uint8_t *bytes = slice.bytes;
    NSUInteger offset = sizeof(header);
    NSUInteger end = MIN(slice.length, offset + header.sizeofcmds);
    for (uint32_t i = 0; i < header.ncmds && offset + sizeof(struct load_command) <= end; i++) {
        struct load_command command;
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > end - offset) break;
        NSString *name = nil;
        if ((command.cmd == LC_LOAD_DYLIB || command.cmd == LC_LOAD_WEAK_DYLIB ||
             command.cmd == LC_REEXPORT_DYLIB || command.cmd == LC_LOAD_UPWARD_DYLIB ||
             command.cmd == LC_ID_DYLIB || command.cmd == LC_RPATH) &&
            command.cmdsize > sizeof(struct dylib_command)) {
            struct dylib_command dylib;
            memcpy(&dylib, bytes + offset, MIN(sizeof(dylib), (size_t)command.cmdsize));
            uint32_t nameOffset = (command.cmd == LC_RPATH)
                ? ((struct rpath_command *)&dylib)->path.offset : dylib.dylib.name.offset;
            if (nameOffset < command.cmdsize) {
                const char *raw = (const char *)bytes + offset + nameOffset;
                NSUInteger maxLength = command.cmdsize - nameOffset;
                NSUInteger length = strnlen(raw, maxLength);
                name = [[NSString alloc] initWithBytes:raw length:length encoding:NSUTF8StringEncoding];
            }
        }
        [commands addObject:@{@"offset": @(offset), @"cmd": @(command.cmd),
                              @"cmdsize": @(command.cmdsize), @"name": name ?: @""}];
        offset += command.cmdsize;
    }
    return commands;
}

static NSUInteger ZSIPHeaderSlackEnd(NSData *slice) {
    struct mach_header_64 header;
    memcpy(&header, slice.bytes, sizeof(header));
    const uint8_t *bytes = slice.bytes;
    NSUInteger slackEnd = slice.length;
    NSUInteger offset = sizeof(header);
    NSUInteger end = MIN(slice.length, offset + header.sizeofcmds);
    for (uint32_t i = 0; i < header.ncmds && offset + sizeof(struct load_command) <= end; i++) {
        struct load_command command;
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > end - offset) break;
        if (command.cmd == LC_SEGMENT_64 && command.cmdsize >= sizeof(struct segment_command_64)) {
            struct segment_command_64 segment;
            memcpy(&segment, bytes + offset, sizeof(segment));
            if (segment.fileoff > 0 && segment.filesize > 0)
                slackEnd = MIN(slackEnd, (NSUInteger)segment.fileoff);
            NSUInteger sectionOffset = offset + sizeof(segment);
            for (uint32_t s = 0; s < segment.nsects &&
                 sectionOffset + sizeof(struct section_64) <= offset + command.cmdsize; s++) {
                struct section_64 section;
                memcpy(&section, bytes + sectionOffset, sizeof(section));
                if (section.offset > 0 && section.size > 0)
                    slackEnd = MIN(slackEnd, (NSUInteger)section.offset);
                sectionOffset += sizeof(section);
            }
        }
        offset += command.cmdsize;
    }
    return slackEnd;
}

// Canonical form for comparing load-command paths. @loader_path and
// @executable_path name the same directory in the main executable (the only
// binary this file adds load commands to), and trailing slashes / "/./" /
// resolvable "/../" segments do not change the directory an rpath means.
// Without this, injecting into an app that already carries e.g.
// "@loader_path/Frameworks" added a second, duplicate rpath
// "@executable_path/Frameworks".
static NSString *ZSIPCanonicalLoadPath(NSString *name) {
    if (!name.length) return @"";
    NSString *path = name;
    while (path.length > 1 && [path hasSuffix:@"/"])
        path = [path substringToIndex:path.length - 1];
    if ([path isEqualToString:@"@loader_path"]) path = @"@executable_path";
    else if ([path hasPrefix:@"@loader_path/"])
        path = [@"@executable_path" stringByAppendingString:[path substringFromIndex:@"@loader_path".length]];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (!part.length || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."] && parts.count > 1 &&
            ![parts.lastObject isEqualToString:@".."]) {
            [parts removeLastObject];
            continue;
        }
        [parts addObject:part];
    }
    NSString *joined = [parts componentsJoinedByString:@"/"];
    if ([path hasPrefix:@"/"]) joined = [@"/" stringByAppendingString:joined];
    return joined;
}

static BOOL ZSIPIsLoadCommand(uint32_t cmd) {
    return cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB ||
           cmd == LC_REEXPORT_DYLIB || cmd == LC_LOAD_UPWARD_DYLIB;
}

static BOOL ZSIPAddLoadCommand(NSMutableData *slice, uint32_t cmd, NSString *name, NSError **error) {
    NSString *canonical = ZSIPCanonicalLoadPath(name);
    NSArray<NSDictionary *> *existingCommands = ZSIPLoadCommands(slice);
    NSMutableArray<NSString *> *rpaths = [NSMutableArray array];
    for (NSDictionary *existing in existingCommands) {
        if ([existing[@"cmd"] unsignedIntValue] == LC_RPATH)
            [rpaths addObject:ZSIPCanonicalLoadPath(existing[@"name"])];
    }
    for (NSDictionary *existing in existingCommands) {
        uint32_t existingCmd = [existing[@"cmd"] unsignedIntValue];
        NSString *existingName = existing[@"name"];
        if (!existingName.length) continue;
        NSString *existingCanonical = ZSIPCanonicalLoadPath(existingName);
        // Same rpath, or the same library already loaded under any load
        // command kind: adding another command would only duplicate it.
        if (cmd == LC_RPATH && existingCmd == LC_RPATH &&
            [existingCanonical isEqualToString:canonical])
            return YES;
        if (ZSIPIsLoadCommand(cmd) && ZSIPIsLoadCommand(existingCmd)) {
            if ([existingCanonical isEqualToString:canonical]) return YES;
            // "@rpath/Foo.dylib" with an rpath of "@executable_path/Frameworks"
            // is the same file as "@executable_path/Frameworks/Foo.dylib".
            if ([existingName hasPrefix:@"@rpath/"]) {
                NSString *rest = [existingName substringFromIndex:@"@rpath/".length];
                for (NSString *rpath in rpaths) {
                    NSString *candidate = ZSIPCanonicalLoadPath(
                        [rpath stringByAppendingPathComponent:rest]);
                    if ([candidate isEqualToString:canonical]) return YES;
                }
            }
            if ([name hasPrefix:@"@rpath/"]) {
                NSString *rest = [name substringFromIndex:@"@rpath/".length];
                for (NSString *rpath in rpaths) {
                    NSString *candidate = ZSIPCanonicalLoadPath(
                        [rpath stringByAppendingPathComponent:rest]);
                    if ([candidate isEqualToString:existingCanonical]) return YES;
                }
            }
        }
    }
    struct mach_header_64 header;
    memcpy(&header, slice.bytes, sizeof(header));
    NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger baseSize = (cmd == LC_RPATH) ? sizeof(struct rpath_command) : sizeof(struct dylib_command);
    NSUInteger cmdsize = (baseSize + nameData.length + 1 + 7) & ~7ULL;
    NSUInteger commandsEnd = sizeof(header) + header.sizeofcmds;
    if (commandsEnd + cmdsize > ZSIPHeaderSlackEnd(slice) || commandsEnd + cmdsize > slice.length) {
        return ZSIPFail(error, ZSIPLoc(@"لا توجد مساحة كافية في ترويسة الملف التنفيذي لإضافة أمر تحميل جديد", @"Not enough room in the executable header to add a new load command"));
    }
    uint8_t *bytes = slice.mutableBytes;
    memset(bytes + commandsEnd, 0, cmdsize);
    if (cmd == LC_RPATH) {
        struct rpath_command command = {cmd, (uint32_t)cmdsize, {(uint32_t)baseSize}};
        memcpy(bytes + commandsEnd, &command, sizeof(command));
    } else {
        struct dylib_command command = {0};
        command.cmd = cmd;
        command.cmdsize = (uint32_t)cmdsize;
        command.dylib.name.offset = (uint32_t)baseSize;
        command.dylib.timestamp = 2;
        command.dylib.current_version = 0x10000;
        command.dylib.compatibility_version = 0x10000;
        memcpy(bytes + commandsEnd, &command, sizeof(command));
    }
    memcpy(bytes + commandsEnd + baseSize, nameData.bytes, nameData.length);
    header.ncmds += 1;
    header.sizeofcmds += (uint32_t)cmdsize;
    memcpy(bytes, &header, sizeof(header));
    return YES;
}

// Remove the single load command at offset, shifting the remaining
// commands down and zeroing the freed tail so header slack stays clean.
static BOOL ZSIPRemoveLoadCommandAtOffset(NSMutableData *slice, NSUInteger offset) {
    if (slice.length < sizeof(struct mach_header_64)) return NO;
    struct mach_header_64 header;
    memcpy(&header, slice.bytes, sizeof(header));
    NSUInteger commandsEnd = sizeof(header) + header.sizeofcmds;
    if (offset + sizeof(struct load_command) > commandsEnd || commandsEnd > slice.length)
        return NO;
    struct load_command command;
    memcpy(&command, (const uint8_t *)slice.bytes + offset, sizeof(command));
    if (command.cmdsize < sizeof(command) || offset + command.cmdsize > commandsEnd)
        return NO;
    uint8_t *bytes = slice.mutableBytes;
    memmove(bytes + offset, bytes + offset + command.cmdsize,
            commandsEnd - (offset + command.cmdsize));
    memset(bytes + commandsEnd - command.cmdsize, 0, command.cmdsize);
    header.ncmds -= 1;
    header.sizeofcmds -= command.cmdsize;
    memcpy(bytes, &header, sizeof(header));
    return YES;
}

// Remove load commands whose name matches exactly. The previous
// suffix match could strip the load command of a different library that
// merely shared a file name (e.g. Frameworks/A/Foo.dylib vs
// Frameworks/B/Foo.dylib), breaking the exported app.
static void ZSIPRemoveLoadCommandsWithNames(NSMutableData *slice, NSSet<NSString *> *names) {
    if (!names.count) return;
    BOOL changed = YES;
    while (changed) {
        changed = NO;
        for (NSDictionary *command in ZSIPLoadCommands(slice)) {
            if (ZSIPIsLoadCommand([command[@"cmd"] unsignedIntValue]) &&
                [names containsObject:command[@"name"]]) {
                changed = ZSIPRemoveLoadCommandAtOffset(
                    slice, [command[@"offset"] unsignedIntegerValue]);
                break;
            }
        }
    }
}

// Drop duplicate LC_RPATH entries (same canonical directory), keeping the
// first. dyld searches rpaths in order, so removing later duplicates of
// the same directory cannot change which library is found.
static void ZSIPRemoveDuplicateRPaths(NSMutableData *slice) {
    BOOL changed = YES;
    while (changed) {
        changed = NO;
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSDictionary *command in ZSIPLoadCommands(slice)) {
            if ([command[@"cmd"] unsignedIntValue] != LC_RPATH) continue;
            NSString *canonical = ZSIPCanonicalLoadPath(command[@"name"]);
            if (!canonical.length) continue;
            if ([seen containsObject:canonical]) {
                changed = ZSIPRemoveLoadCommandAtOffset(
                    slice, [command[@"offset"] unsignedIntegerValue]);
                break;
            }
            [seen addObject:canonical];
        }
    }
}

// Write a bare ad-hoc CodeDirectory (SHA-256, 16K pages) into the slice.
// This is a placeholder signature: the user's signer replaces it.
static BOOL ZSIPAdHocSignSlice(NSMutableData *slice, NSString *identifier,
                               NSData *infoPlist, NSData *codeResources, NSError **error) {
    struct mach_header_64 header;
    if (slice.length < sizeof(header)) return ZSIPFail(error, ZSIPLoc(@"ملف Mach-O ناقص", @"The Mach-O file is truncated"));
    memcpy(&header, slice.bytes, sizeof(header));
    if (header.magic != MH_MAGIC_64) return ZSIPFail(error, ZSIPLoc(@"الملف ليس Mach-O ‏64 بت", @"The file is not a 64-bit Mach-O"));
    NSUInteger signatureOffset = NSNotFound, linkeditOffset = NSNotFound;
    struct linkedit_data_command signature = {0};
    struct segment_command_64 linkedit = {0}, text = {0};
    BOOL hasText = NO;
    const uint8_t *bytes = slice.bytes;
    NSUInteger offset = sizeof(header);
    NSUInteger end = MIN(slice.length, offset + header.sizeofcmds);
    for (uint32_t i = 0; i < header.ncmds && offset + sizeof(struct load_command) <= end; i++) {
        struct load_command command;
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > end - offset)
            return ZSIPFail(error, ZSIPLoc(@"أوامر تحميل Mach-O تالفة", @"The Mach-O load commands are corrupted"));
        if (command.cmd == LC_CODE_SIGNATURE && command.cmdsize >= sizeof(signature)) {
            signatureOffset = offset;
            memcpy(&signature, bytes + offset, sizeof(signature));
        } else if (command.cmd == LC_SEGMENT_64 && command.cmdsize >= sizeof(struct segment_command_64)) {
            struct segment_command_64 segment;
            memcpy(&segment, bytes + offset, sizeof(segment));
            if (strncmp(segment.segname, "__LINKEDIT", 16) == 0) {
                linkeditOffset = offset;
                linkedit = segment;
            } else if (strncmp(segment.segname, "__TEXT", 16) == 0) {
                text = segment;
                hasText = YES;
            }
        }
        offset += command.cmdsize;
    }
    if (linkeditOffset == NSNotFound) return ZSIPFail(error, ZSIPLoc(@"لا يوجد مقطع __LINKEDIT للتوقيع", @"No __LINKEDIT segment available for signing"));

    uint32_t codeLimit;
    if (signatureOffset != NSNotFound) {
        if (signature.dataoff == 0 || signature.dataoff > slice.length)
            return ZSIPFail(error, ZSIPLoc(@"موضع التوقيع الأصلي غير صالح", @"The original signature location is invalid"));
        codeLimit = signature.dataoff;
    } else {
        codeLimit = (uint32_t)((slice.length + 15) & ~15ULL);
    }
    const uint32_t pageSize = 16384;
    const uint32_t specialCount = 7;
    uint32_t codeSlots = (codeLimit + pageSize - 1) / pageSize;
    NSData *identData = [identifier dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    const uint32_t cdHeaderSize = 88;
    uint32_t identOffset = cdHeaderSize;
    uint32_t hashOffset = (identOffset + (uint32_t)identData.length + 1 + 7) & ~7U;
    hashOffset += specialCount * CC_SHA256_DIGEST_LENGTH;
    uint32_t cdLength = hashOffset + codeSlots * CC_SHA256_DIGEST_LENGTH;
    uint32_t superLength = 12 + 8 + cdLength;
    uint32_t needed = (superLength + 15) & ~15U;

    if (signatureOffset == NSNotFound) {
        // Append a signature and add LC_CODE_SIGNATURE in header slack.
        NSUInteger commandsEnd = sizeof(header) + header.sizeofcmds;
        if (commandsEnd + sizeof(signature) > ZSIPHeaderSlackEnd(slice))
            return ZSIPFail(error, ZSIPLoc(@"لا توجد مساحة في الترويسة لإضافة توقيع", @"Not enough room in the header to add a signature"));
        if (slice.length < codeLimit) [slice increaseLengthBy:codeLimit - slice.length];
        [slice increaseLengthBy:needed];
        uint8_t *mutable = slice.mutableBytes;
        struct linkedit_data_command command = {LC_CODE_SIGNATURE, sizeof(command), codeLimit, needed};
        memcpy(mutable + commandsEnd, &command, sizeof(command));
        header.ncmds += 1;
        header.sizeofcmds += sizeof(command);
        memcpy(mutable, &header, sizeof(header));
        signature = command;
        signatureOffset = commandsEnd;
        // Grow __LINKEDIT to cover the appended signature.
        struct segment_command_64 updated = linkedit;
        uint64_t newEnd = (uint64_t)codeLimit + needed;
        if (newEnd > updated.fileoff + updated.filesize) {
            updated.filesize = newEnd - updated.fileoff;
            uint64_t vmSize = (updated.filesize + 0x3fffULL) & ~0x3fffULL;
            if (vmSize > updated.vmsize) updated.vmsize = vmSize;
            memcpy(mutable + linkeditOffset, &updated, sizeof(updated));
        }
    } else if (signature.datasize < needed) {
        BOOL atEOF = (uint64_t)signature.dataoff + signature.datasize == slice.length &&
                     linkedit.fileoff + linkedit.filesize == slice.length;
        if (!atEOF) return ZSIPFail(error, ZSIPLoc(@"مساحة التوقيع الأصلية صغيرة ولا يمكن توسيعها بأمان", @"The original signature space is too small and cannot be expanded safely"));
        [slice setLength:codeLimit];
        [slice increaseLengthBy:needed];
        uint8_t *mutable = slice.mutableBytes;
        struct linkedit_data_command updated = signature;
        updated.datasize = needed;
        memcpy(mutable + signatureOffset, &updated, sizeof(updated));
        signature = updated;
        struct segment_command_64 updatedLinkedit = linkedit;
        updatedLinkedit.filesize = (uint64_t)codeLimit + needed - updatedLinkedit.fileoff;
        uint64_t vmSize = (updatedLinkedit.filesize + 0x3fffULL) & ~0x3fffULL;
        if (vmSize > updatedLinkedit.vmsize) updatedLinkedit.vmsize = vmSize;
        memcpy(mutable + linkeditOffset, &updatedLinkedit, sizeof(updatedLinkedit));
    }

    uint8_t *mutable = slice.mutableBytes;
    uint8_t *super = mutable + signature.dataoff;
    memset(super, 0, signature.datasize);
    ZSWriteBE32(super, 0xFADE0CC0);
    ZSWriteBE32(super + 4, superLength);
    ZSWriteBE32(super + 8, 1);
    ZSWriteBE32(super + 12, 0);
    ZSWriteBE32(super + 16, 20);
    uint8_t *cd = super + 20;
    ZSWriteBE32(cd, 0xFADE0C02);
    ZSWriteBE32(cd + 4, cdLength);
    ZSWriteBE32(cd + 8, 0x20400);
    ZSWriteBE32(cd + 12, 0x2); // CS_ADHOC
    ZSWriteBE32(cd + 16, hashOffset);
    ZSWriteBE32(cd + 20, identOffset);
    ZSWriteBE32(cd + 24, specialCount);
    ZSWriteBE32(cd + 28, codeSlots);
    ZSWriteBE32(cd + 32, codeLimit);
    cd[36] = CC_SHA256_DIGEST_LENGTH;
    cd[37] = 2; // SHA-256
    cd[38] = 0;
    cd[39] = 14; // 16K pages
    if (hasText) {
        uint64_t execBase = text.fileoff;
        uint64_t execLimit = text.filesize;
        for (int i = 0; i < 8; i++) {
            cd[64 + i] = (execBase >> (56 - i * 8)) & 0xff;
            cd[72 + i] = (execLimit >> (56 - i * 8)) & 0xff;
        }
        if (header.filetype == MH_EXECUTE) ZSWriteBE32(cd + 80, 0x1);
    }
    memcpy(cd + identOffset, identData.bytes, identData.length);
    // Special slots: -1 Info.plist, -3 CodeResources (others zero).
    if (infoPlist.length)
        CC_SHA256(infoPlist.bytes, (CC_LONG)infoPlist.length,
                  cd + hashOffset - 1 * CC_SHA256_DIGEST_LENGTH);
    if (codeResources.length)
        CC_SHA256(codeResources.bytes, (CC_LONG)codeResources.length,
                  cd + hashOffset - 3 * CC_SHA256_DIGEST_LENGTH);
    for (uint32_t page = 0; page < codeSlots; page++) {
        uint64_t start = (uint64_t)page * pageSize;
        uint32_t length = (uint32_t)MIN((uint64_t)pageSize, codeLimit - start);
        CC_SHA256(mutable + start, length, cd + hashOffset + page * CC_SHA256_DIGEST_LENGTH);
    }
    return YES;
}

static BOOL ZSIPAdHocSignFile(NSString *path, NSString *identifier,
                              NSData *infoPlist, NSData *codeResources, NSError **error) {
    return ZSIPTransformMachO(path, ^BOOL(NSMutableData *slice, NSError **sliceError) {
        return ZSIPAdHocSignSlice(slice, identifier, infoPlist, codeResources, sliceError);
    }, error);
}

static NSArray<NSString *> *ZSIPLoadedLibraryNames(NSString *executablePath) {
    NSData *data = [NSData dataWithContentsOfFile:executablePath];
    NSMutableArray<NSValue *> *slices = [NSMutableArray array];
    if (!data || !ZSIPParseSlices(data, slices, nil)) return @[];
    NSMutableSet *names = [NSMutableSet set];
    for (NSValue *value in slices) {
        ZSIPSlice slice;
        [value getValue:&slice];
        NSData *sliceData = [data subdataWithRange:NSMakeRange(slice.offset, slice.size)];
        if (!ZSIPIsARM64Slice(sliceData, NULL)) continue;
        for (NSDictionary *command in ZSIPLoadCommands(sliceData)) {
            uint32_t cmd = [command[@"cmd"] unsignedIntValue];
            if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB ||
                cmd == LC_REEXPORT_DYLIB || cmd == LC_LOAD_UPWARD_DYLIB) {
                NSString *name = command[@"name"];
                if (name.length) [names addObject:name];
            }
        }
    }
    return names.allObjects;
}

// The Mach-O binary inside a library entry: the file itself for a dylib,
// the bundle executable for a framework (its name is not guaranteed to
// match the framework name).
static NSString *ZSIPLibraryBinaryPath(NSString *path, BOOL isFramework) {
    if (!isFramework) return path;
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
                           [path stringByAppendingPathComponent:@"Info.plist"]];
    NSString *executable = plist[@"CFBundleExecutable"];
    if (![executable isKindOfClass:NSString.class] || !executable.length)
        executable = path.lastPathComponent.stringByDeletingPathExtension;
    return [path stringByAppendingPathComponent:executable];
}

static NSString *ZSIPStandardPath(NSString *path) {
    if (!path.length) return @"";
    return path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
}

// Absolute paths a load-command name can resolve to, given the referencing
// binary and its rpaths. Empty for bare names dyld resolves via its own
// search paths, which cannot be pinned to a file inside the app.
static NSString *ZSIPExecutableDirectory(NSString *appPath, NSString *binaryPath) {
    if (![binaryPath hasPrefix:[appPath stringByAppendingString:@"/"]]) return appPath;
    NSString *relative = [binaryPath substringFromIndex:appPath.length + 1];
    NSArray<NSString *> *components = relative.pathComponents;
    for (NSUInteger i = 0; i < components.count; i++) {
        if ([components[i] hasSuffix:@".appex"] || [components[i] hasSuffix:@".app"]) {
            NSString *directory = appPath;
            for (NSUInteger j = 0; j <= i; j++)
                directory = [directory stringByAppendingPathComponent:components[j]];
            return directory;
        }
    }
    return appPath;
}

static NSArray<NSString *> *ZSIPLoadNameCandidates(NSString *name, NSString *appPath,
                                                   NSString *binaryPath,
                                                   NSArray<NSString *> *rpaths) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *loaderDir = binaryPath.stringByDeletingLastPathComponent;
    NSString *executableDir = ZSIPExecutableDirectory(appPath, binaryPath);
    if ([name isEqualToString:@"@executable_path"]) {
        [candidates addObject:executableDir];
    } else if ([name hasPrefix:@"@executable_path/"]) {
        [candidates addObject:[executableDir stringByAppendingPathComponent:
                               [name substringFromIndex:@"@executable_path/".length]]];
    } else if ([name isEqualToString:@"@loader_path"]) {
        [candidates addObject:loaderDir];
    } else if ([name hasPrefix:@"@loader_path/"]) {
        [candidates addObject:[loaderDir stringByAppendingPathComponent:
                               [name substringFromIndex:@"@loader_path/".length]]];
    } else if ([name hasPrefix:@"@rpath/"]) {
        NSString *rest = [name substringFromIndex:@"@rpath/".length];
        for (NSString *rpath in rpaths) {
            NSString *base = nil;
            if ([rpath isEqualToString:@"@executable_path"]) base = executableDir;
            else if ([rpath hasPrefix:@"@executable_path/"])
                base = [executableDir stringByAppendingPathComponent:
                        [rpath substringFromIndex:@"@executable_path/".length]];
            else if ([rpath isEqualToString:@"@loader_path"]) base = loaderDir;
            else if ([rpath hasPrefix:@"@loader_path/"])
                base = [loaderDir stringByAppendingPathComponent:
                        [rpath substringFromIndex:@"@loader_path/".length]];
            else if (rpath.isAbsolutePath) base = rpath;
            if (base) [candidates addObject:[base stringByAppendingPathComponent:rest]];
        }
    } else if (name.isAbsolutePath) {
        [candidates addObject:name];
    }
    NSMutableArray<NSString *> *standardized = [NSMutableArray array];
    for (NSString *candidate in candidates)
        [standardized addObject:ZSIPStandardPath(candidate)];
    return standardized;
}

// Mach-O binaries worth scanning for library references: the main
// executable, every dylib in the bundle, and the executable of every
// nested framework / extension / app.
static NSArray<NSString *> *ZSIPBundleBinaries(NSString *appPath, NSString *executablePath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableOrderedSet<NSString *> *binaries = [NSMutableOrderedSet orderedSet];
    if (executablePath.length) [binaries addObject:executablePath];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:appPath];
    NSString *relative;
    while ((relative = [enumerator nextObject])) {
        NSString *full = [appPath stringByAppendingPathComponent:relative];
        if ([relative hasSuffix:@".dylib"]) {
            [binaries addObject:full];
        } else if ([relative hasSuffix:@".framework"] || [relative hasSuffix:@".appex"] ||
                   [relative hasSuffix:@".app"]) {
            NSString *binary = ZSIPLibraryBinaryPath(full, YES);
            if ([fm fileExistsAtPath:binary]) [binaries addObject:binary];
        }
    }
    return binaries.array;
}

// Every load command in the bundle that references the given library
// binary. Each entry: binary (path relative to the app), cmd, name.
// Deleting a library is only safe when this list is empty or limited to
// the main executable (whose load commands we can remove) and weak loads
// (which dyld tolerates missing); anything else would leave a dangling
// reference and the exported app would crash at launch.
static NSArray<NSDictionary *> *ZSIPLibraryReferences(NSString *appPath,
                                                      NSString *executablePath,
                                                      NSString *targetBinaryPath) {
    NSString *target = ZSIPStandardPath(targetBinaryPath);
    NSMutableArray<NSDictionary *> *references = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *binary in ZSIPBundleBinaries(appPath, executablePath)) {
        if ([ZSIPStandardPath(binary) isEqualToString:target]) continue;
        NSData *data = [NSData dataWithContentsOfFile:binary];
        NSMutableArray<NSValue *> *slices = [NSMutableArray array];
        if (!data || !ZSIPParseSlices(data, slices, nil)) continue;
        NSString *relativeBinary = [binary hasPrefix:[appPath stringByAppendingString:@"/"]]
            ? [binary substringFromIndex:appPath.length + 1] : binary.lastPathComponent;
        for (NSValue *value in slices) {
            ZSIPSlice slice;
            [value getValue:&slice];
            NSData *sliceData = [data subdataWithRange:NSMakeRange(slice.offset, slice.size)];
            if (!ZSIPIsARM64Slice(sliceData, NULL)) continue;
            NSArray<NSDictionary *> *commands = ZSIPLoadCommands(sliceData);
            NSMutableArray<NSString *> *rpaths = [NSMutableArray array];
            for (NSDictionary *command in commands) {
                if ([command[@"cmd"] unsignedIntValue] == LC_RPATH &&
                    [command[@"name"] length])
                    [rpaths addObject:command[@"name"]];
            }
            for (NSDictionary *command in commands) {
                uint32_t cmd = [command[@"cmd"] unsignedIntValue];
                if (!ZSIPIsLoadCommand(cmd)) continue;
                NSString *name = command[@"name"];
                if (!name.length) continue;
                BOOL matches = [ZSIPLoadNameCandidates(name, appPath, binary, rpaths)
                                containsObject:target];
                // A bare file name cannot be resolved exactly; treat a
                // name match as a reference so deletion stays conservative.
                if (!matches && ![name containsString:@"/"] &&
                    [name isEqualToString:targetBinaryPath.lastPathComponent])
                    matches = YES;
                if (!matches) continue;
                NSString *key = [NSString stringWithFormat:@"%@|%u|%@",
                                 relativeBinary, cmd, name];
                if ([seen containsObject:key]) continue;
                [seen addObject:key];
                [references addObject:@{@"binary": relativeBinary, @"cmd": @(cmd),
                                        @"name": name}];
            }
        }
    }
    return references;
}

static BOOL ZSIPRegenerateCodeResources(NSString *bundlePath, NSString *executableName, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    NSMutableDictionary *files2 = [NSMutableDictionary dictionary];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:bundlePath];
    NSString *relative;
    while ((relative = [enumerator nextObject])) {
        if ([relative isEqualToString:executableName] ||
            [relative isEqualToString:@"Info.plist"] ||
            [relative isEqualToString:@"PkgInfo"] ||
            [relative isEqualToString:@"embedded.mobileprovision"] ||
            [relative hasPrefix:@"_CodeSignature/"] ||
            [relative hasPrefix:@"SC_Info/"]) continue;
        NSString *full = [bundlePath stringByAppendingPathComponent:relative];
        struct stat st;
        if (lstat(full.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        unsigned char sha1[CC_SHA1_DIGEST_LENGTH];
        unsigned char sha256[CC_SHA256_DIGEST_LENGTH];
        CC_SHA1(data.bytes, (CC_LONG)data.length, sha1);
        CC_SHA256(data.bytes, (CC_LONG)data.length, sha256);
        BOOL optional = [relative rangeOfString:@".lproj/"].location != NSNotFound;
        if (optional) {
            files[relative] = @{@"hash": [NSData dataWithBytes:sha1 length:sizeof(sha1)], @"optional": @YES};
            files2[relative] = @{@"hash2": [NSData dataWithBytes:sha256 length:sizeof(sha256)], @"optional": @YES};
        } else {
            files[relative] = [NSData dataWithBytes:sha1 length:sizeof(sha1)];
            files2[relative] = @{@"hash2": [NSData dataWithBytes:sha256 length:sizeof(sha256)]};
        }
    }
    NSDictionary *rules = @{
        @"^.*": @YES,
        @"^.*\\.lproj/": @{@"optional": @YES, @"weight": @1000},
        @"^.*\\.lproj/locversion.plist$": @{@"omit": @YES, @"weight": @1100},
        @"^Base\\.lproj/": @{@"weight": @1010},
        @"^version\\.plist$": @YES
    };
    NSDictionary *rules2 = @{
        @".*": @YES,
        @".*\\.dSYM($|/)": @{@"weight": @11},
        @"^(.*/)?\\.DS_Store$": @{@"omit": @YES, @"weight": @2000},
        @"^.*\\.lproj/": @{@"optional": @YES, @"weight": @1000},
        @"^.*\\.lproj/locversion.plist$": @{@"omit": @YES, @"weight": @1100},
        @"^Base\\.lproj/": @{@"weight": @1010},
        @"^Info\\.plist$": @{@"omit": @YES, @"weight": @20},
        @"^PkgInfo$": @{@"omit": @YES, @"weight": @20},
        @"^embedded\\.mobileprovision$": @{@"weight": @20},
        @"^version\\.plist$": @YES
    };
    NSDictionary *resources = @{@"files": files, @"files2": files2, @"rules": rules, @"rules2": rules2};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:resources
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:error];
    if (!data) return NO;
    NSString *dir = [bundlePath stringByAppendingPathComponent:@"_CodeSignature"];
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    return [data writeToFile:[dir stringByAppendingPathComponent:@"CodeResources"]
                     options:NSDataWritingAtomic error:error];
}

#pragma mark - View controller

typedef NS_ENUM(NSInteger, ZSIPPickerMode) {
    ZSIPPickerIPA,
    ZSIPPickerDylib,
};

typedef NS_ENUM(NSInteger, ZSIPSectionKind) {
    ZSIPSectionApp,
    ZSIPSectionEdit,
    ZSIPSectionLibraries,
    ZSIPSectionExport,
    ZSIPSectionSaved,
    ZSIPSectionPreview,
};

#pragma mark - IPA file browser / editor

// Universal file browser for the imported IPA working tree. Every file
// opens in something: text/plist editor, image/audio/video/PDF preview,
// archive listing, font preview, SQLite tables, or a hex viewer/editor
// with file info as the final fallback. No FairPlay decryption: an
// encrypted executable opens as hex/info only.

#import <AVFoundation/AVFoundation.h>
#import <WebKit/WebKit.h>
#import <CoreText/CoreText.h>
#import <dlfcn.h>

static NSString *ZSIPFBSize(unsigned long long size) {
    return [NSByteCountFormatter stringFromByteCount:(long long)size
                                          countStyle:NSByteCountFormatterCountStyleFile];
}
static BOOL ZSIPFBExtIn(NSString *path, NSArray<NSString *> *exts) {
    return [exts containsObject:path.pathExtension.lowercaseString];
}
static BOOL ZSIPFBIsTextPath(NSString *path) {
    static NSArray *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[@"txt", @"text", @"md", @"markdown", @"json", @"xml", @"html", @"htm",
                 @"css", @"js", @"mjs", @"ts", @"lua", @"luau", @"py", @"rb", @"php",
                 @"c", @"h", @"m", @"mm", @"cpp", @"hpp", @"swift", @"java", @"kt",
                 @"ini", @"cfg", @"conf", @"config", @"csv", @"tsv", @"log", @"yml",
                 @"yaml", @"toml", @"sh", @"zsh", @"plist", @"strings", @"entitlements",
                 @"xcent", @"nib", @"storyboard", @"xib", @"svg", @"glsl", @"metal",
                 @"shader", @"vert", @"frag", @"properties", @"gradle", @"podspec",
                 @"lock", @"gitignore", @"rtf", @"srt", @"vtt", @"ass", @"po", @"stringsdict"];
    });
    if (ZSIPFBExtIn(path, exts)) return YES;
    NSString *name = path.lastPathComponent.lowercaseString;
    return [name isEqualToString:@"license"] || [name isEqualToString:@"readme"] ||
           [name isEqualToString:@"makefile"] || [name isEqualToString:@"pkginfo"] ||
           [name hasSuffix:@".strings"] || ![name containsString:@"."];
}
static BOOL ZSIPFBIsImagePath(NSString *path) {
    return ZSIPFBExtIn(path, @[@"png", @"jpg", @"jpeg", @"gif", @"bmp", @"tiff", @"tif",
                               @"webp", @"heic", @"heif", @"ico", @"icns"]);
}
static BOOL ZSIPFBIsAudioPath(NSString *path) {
    return ZSIPFBExtIn(path, @[@"mp3", @"m4a", @"aac", @"wav", @"aiff", @"aif", @"caf",
                               @"flac", @"ogg", @"opus", @"wma", @"mid", @"midi"]);
}
static BOOL ZSIPFBIsVideoPath(NSString *path) {
    return ZSIPFBExtIn(path, @[@"mp4", @"mov", @"m4v", @"avi", @"mkv", @"webm", @"3gp"]);
}
static BOOL ZSIPFBIsArchivePath(NSString *path) {
    return ZSIPFBExtIn(path, @[@"zip", @"ipa", @"jar", @"car", @"tar", @"gz", @"tgz",
                               @"bz2", @"xz", @"7z", @"rar", @"deb"]);
}
static BOOL ZSIPFBIsFontPath(NSString *path) {
    return ZSIPFBExtIn(path, @[@"ttf", @"otf", @"ttc", @"woff", @"woff2"]);
}
static BOOL ZSIPFBIsSQLitePath(NSString *path) {
    if (ZSIPFBExtIn(path, @[@"sqlite", @"sqlite3", @"db", @"sqlitedb"])) return YES;
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!h) return NO;
    NSData *head = [h readDataOfLength:16];
    [h closeFile];
    return head.length == 16 &&
        memcmp(head.bytes, "SQLite format 3\0", 16) == 0;
}
static NSString *ZSIPFBIcon(NSString *path, BOOL isDir) {
    if (isDir) return @"folder.fill";
    if (ZSIPFBIsImagePath(path)) return @"photo";
    if (ZSIPFBIsAudioPath(path)) return @"music.note";
    if (ZSIPFBIsVideoPath(path)) return @"film";
    if (ZSIPFBIsArchivePath(path)) return @"archivebox";
    if (ZSIPFBIsFontPath(path)) return @"textformat";
    if (ZSIPFBExtIn(path, @[@"plist", @"strings", @"stringsdict"])) return @"list.bullet.rectangle";
    if (ZSIPFBExtIn(path, @[@"pdf"])) return @"doc.richtext";
    if (ZSIPFBExtIn(path, @[@"dylib", @"framework", @"a", @"o"])) return @"books.vertical";
    if (ZSIPFBExtIn(path, @[@"sqlite", @"sqlite3", @"db"])) return @"cylinder.split.1x2";
    if (ZSIPFBIsTextPath(path)) return @"doc.text";
    return @"doc";
}
static NSString *ZSIPFBSHA256(NSString *path) {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!h) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    @try {
        while (YES) {
            @autoreleasepool {
                NSData *chunk = [h readDataOfLength:1024 * 1024];
                if (!chunk.length) break;
                CC_SHA256_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length);
            }
        }
    } @catch (NSException *e) { [h closeFile]; return nil; }
    [h closeFile];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
static BOOL ZSIPFBWritePreserving(NSString *path, NSData *data, NSError **error) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    NSNumber *perm = attrs[NSFilePosixPermissions];
    if (![data writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    if (perm) [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: perm}
                                              ofItemAtPath:path error:nil];
    return YES;
}
static void ZSIPFBAlert(UIViewController *vc, NSString *title, NSString *message) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حسناً", @"OK")
                                           style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
static NSString *ZSIPFBStringsPreview(NSString *path, NSUInteger maxBytes) {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!h) return @"";
    NSData *data = [h readDataOfLength:maxBytes];
    [h closeFile];
    const uint8_t *b = data.bytes;
    NSMutableString *out = [NSMutableString string];
    NSMutableString *run = [NSMutableString string];
    for (NSUInteger i = 0; i < data.length; i++) {
        uint8_t c = b[i];
        if (c >= 32 && c < 127) [run appendFormat:@"%c", c];
        else {
            if (run.length >= 4) { [out appendString:run]; [out appendString:@"\n"]; }
            [run setString:@""];
            if (out.length > 20000) break;
        }
    }
    if (run.length >= 4) [out appendString:run];
    return out.length ? out : ZSIPLoc(@"لا توجد نصوص مقروءة في بداية الملف", @"No readable text at the start of the file");
}

@class ZSIPFileBrowserVC;
typedef void (^ZSIPFBChangedBlock)(void);

// Shared state across pushed browser levels (clipboard, trash, sort).
@interface ZSIPFBState : NSObject
@property (nonatomic, copy) NSString *rootPath;      // extracted tree root
@property (nonatomic, copy) NSString *trashPath;     // outside extracted tree
@property (nonatomic, strong) NSMutableArray<NSString *> *clipboard;
@property (nonatomic, assign) BOOL clipboardCut;
@property (nonatomic, assign) NSInteger sortMode;    // 0 name 1 size 2 date 3 type
@property (nonatomic, copy) ZSIPFBChangedBlock onChanged;
@end
@implementation ZSIPFBState
@end

#pragma mark Hex viewer / editor (interface; implementation below)

@interface ZSIPHexVC : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) ZSIPFBState *state;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, assign) unsigned long long fileSize;
@property (nonatomic, assign) unsigned long long offset;
@property (nonatomic, assign) BOOL editMode;
@end


static BOOL ZSIPFBInsideRoot(ZSIPFBState *state, NSString *path) {
    NSString *root = state.rootPath.stringByStandardizingPath;
    NSString *std = path.stringByStandardizingPath;
    return [std isEqualToString:root] ||
           [std hasPrefix:[root stringByAppendingString:@"/"]];
}
static NSString *ZSIPFBRel(ZSIPFBState *state, NSString *path) {
    NSString *root = state.rootPath.stringByStandardizingPath;
    NSString *std = path.stringByStandardizingPath;
    if ([std isEqualToString:root]) return @"";
    if ([std hasPrefix:[root stringByAppendingString:@"/"]])
        return [std substringFromIndex:root.length + 1];
    return std.lastPathComponent;
}

#pragma mark Keyboard dismissal (all IPA editors)

// Clear Done button above the keyboard so it can always be closed,
// even when the editor fills the whole screen (plist editor included).
static UIToolbar *ZSIPKeyboardDoneBar(id target, SEL action) {
    UIToolbar *bar = [[UIToolbar alloc]
        initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, 44)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UIBarButtonItem *space = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc]
        initWithTitle:ZSIPLoc(@"تم — إغلاق الكيبورد", @"Done — Close Keyboard")
                style:UIBarButtonItemStyleDone target:target action:action];
    done.image = [UIImage systemImageNamed:@"keyboard.chevron.compact.down"];
    bar.items = @[space, done];
    [bar sizeToFit];
    return bar;
}

// Tap on blank area below the text (or outside controls) closes the
// keyboard; taps on text keep placing the cursor/selection.
static BOOL ZSIPBlankTapShouldDismiss(UITouch *touch) {
    for (UIView *v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:UITextView.class]) {
            UITextView *text = (UITextView *)v;
            if (!text.isFirstResponder) return NO;
            CGRect used = [text.layoutManager
                usedRectForTextContainer:text.textContainer];
            CGPoint point = [touch locationInView:text];
            return point.y > CGRectGetMaxY(used) +
                             text.textContainerInset.top + 18;
        }
        if ([v isKindOfClass:UITextField.class]) return NO;
        if ([v isKindOfClass:UIControl.class]) return NO;
        if ([v isKindOfClass:UITableViewCell.class]) return NO;
    }
    return YES;
}

#pragma mark Text / plist editor

@interface ZSIPTextEditorVC : UIViewController <UITextViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) ZSIPFBState *state;
@property (nonatomic, copy) NSString *initialSearch;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, assign) BOOL dirty;
@property (nonatomic, assign) BOOL plistMode;
@property (nonatomic, assign) BOOL plistBinary;
@property (nonatomic, assign) BOOL readOnlyChunk;
@end

@implementation ZSIPTextEditorVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.path.lastPathComponent;
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.textView.backgroundColor = ZSTheme.backgroundColor;
    self.textView.textColor = UIColor.labelColor;
    self.textView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.textView.smartQuotesType = UITextSmartQuotesTypeNo;
    self.textView.smartDashesType = UITextSmartDashesTypeNo;
    self.textView.delegate = self;
    // Keyboard must always be closable: swipe down interactively, tap
    // blank area, or the clear Done bar above the keyboard.
    self.textView.keyboardDismissMode =
        UIScrollViewKeyboardDismissModeInteractive;
    self.textView.alwaysBounceVertical = YES;
    self.textView.inputAccessoryView =
        ZSIPKeyboardDoneBar(self, @selector(dismissKeyboard));
    [self.view addSubview:self.textView];
    UITapGestureRecognizer *blankTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissKeyboard)];
    blankTap.cancelsTouchesInView = NO;
    blankTap.delegate = self;
    [self.view addGestureRecognizer:blankTap];

    UIBarButtonItem *save = [[UIBarButtonItem alloc]
        initWithTitle:ZSIPLoc(@"حفظ", @"Save") style:UIBarButtonItemStyleDone
               target:self action:@selector(saveFile)];
    UIBarButtonItem *find = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]
                style:UIBarButtonItemStylePlain target:self action:@selector(findReplace)];
    UIBarButtonItem *menu = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                style:UIBarButtonItemStylePlain target:self action:@selector(showMenu:)];
    self.navigationItem.rightBarButtonItems = @[save, find, menu];
    [self loadFile];
}

- (void)dismissKeyboard { [self.view endEditing:YES]; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldReceiveTouch:(UITouch *)touch {
    return ZSIPBlankTapShouldDismiss(touch);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)b {
    return YES;
}

- (void)loadFile {
    unsigned long long size = [[NSFileManager.defaultManager
        attributesOfItemAtPath:self.path error:nil][NSFileSize] unsignedLongLongValue];
    const unsigned long long cap = 4ULL * 1024 * 1024;
    NSData *data = nil;
    if (size > cap) {
        NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:self.path];
        data = [h readDataOfLength:(NSUInteger)cap];
        [h closeFile];
        self.readOnlyChunk = YES;
    } else {
        data = [NSData dataWithContentsOfFile:self.path];
    }
    if (!data) {
        self.textView.text = ZSIPLoc(@"تعذر قراءة الملف", @"Could not read the file");
        self.textView.editable = NO;
        return;
    }
    // Plist (binary or XML): show as editable XML, save back in the
    // original format so the app keeps reading it the same way.
    if (ZSIPFBExtIn(self.path, @[@"plist", @"strings", @"stringsdict", @"entitlements", @"xcent"]) &&
        !self.readOnlyChunk) {
        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                             options:NSPropertyListImmutable
                                                              format:nil error:nil];
        if (plist) {
            self.plistMode = YES;
            self.plistBinary = data.length >= 8 &&
                memcmp(data.bytes, "bplist00", 8) == 0;
            NSData *xml = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                     format:NSPropertyListXMLFormat_v1_0
                                                                    options:0 error:nil];
            if (xml) {
                self.textView.text = [[NSString alloc] initWithData:xml
                                                           encoding:NSUTF8StringEncoding];
                [self afterLoad];
                return;
            }
        }
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    self.textView.text = text ?: @"";
    if (self.readOnlyChunk) {
        self.textView.editable = NO;
        ZSIPFBAlert(self, ZSIPLoc(@"ملف كبير", @"Large File"),
            [NSString stringWithFormat:
                ZSIPLoc(@"حجم الملف %@. يُعرض أول %@ للقراءة فقط حتى لا يتجمد التطبيق، ويمكنك فتحه بصيغة Hex أو تصديره كاملاً.",
                        @"The file is %@. The first %@ is shown read-only so the app does not freeze; open it as Hex or export it in full."),
                ZSIPFBSize(size), ZSIPFBSize(cap)]);
    }
    [self afterLoad];
}

- (void)afterLoad {
    self.dirty = NO;
    if (self.initialSearch.length) {
        NSRange r = [self.textView.text rangeOfString:self.initialSearch
                                              options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound) {
            self.textView.selectedRange = r;
            [self.textView scrollRangeToVisible:r];
        }
    }
}

- (void)textViewDidChange:(UITextView *)textView {
    if (!self.dirty) {
        self.dirty = YES;
        self.title = [self.path.lastPathComponent stringByAppendingString:@" •"];
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"chevron.backward"]
                    style:UIBarButtonItemStylePlain target:self action:@selector(backTapped)];
    }
}

- (void)backTapped {
    if (!self.dirty) { [self.navigationController popViewControllerAnimated:YES]; return; }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"تغييرات غير محفوظة", @"Unsaved Changes")
                         message:ZSIPLoc(@"حفظ التغييرات قبل الخروج؟", @"Save changes before leaving?")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حفظ وخروج", @"Save & Leave")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *x) {
        if ([self saveFile]) [self.navigationController popViewControllerAnimated:YES];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"خروج بدون حفظ", @"Leave Without Saving")
                                           style:UIAlertActionStyleDestructive
                                         handler:^(UIAlertAction *x) {
        [self.navigationController popViewControllerAnimated:YES];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                           style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (BOOL)saveFile {
    if (self.readOnlyChunk) {
        ZSIPFBAlert(self, ZSIPLoc(@"للقراءة فقط", @"Read-Only"),
                    ZSIPLoc(@"هذا الجزء المعروض من ملف كبير لا يُحفظ حتى لا يُقتطع الملف.",
                            @"This displayed part of a large file is not saved, so the file is not truncated."));
        return NO;
    }
    NSData *data = nil;
    if (self.plistMode) {
        NSData *xml = [self.textView.text dataUsingEncoding:NSUTF8StringEncoding];
        NSError *error = nil;
        id plist = [NSPropertyListSerialization propertyListWithData:xml
                                                             options:NSPropertyListImmutable
                                                              format:nil error:&error];
        if (!plist) {
            ZSIPFBAlert(self, ZSIPLoc(@"صيغة Plist غير صحيحة", @"Invalid Plist"),
                        error.localizedDescription ?: ZSIPLoc(@"تحقق من النص ثم حاول مجدداً", @"Check the text and try again"));
            return NO;
        }
        data = [NSPropertyListSerialization
            dataWithPropertyList:plist
                          format:self.plistBinary ? NSPropertyListBinaryFormat_v1_0
                                                  : NSPropertyListXMLFormat_v1_0
                         options:0 error:&error];
        if (!data) {
            ZSIPFBAlert(self, ZSIPLoc(@"تعذر الحفظ", @"Save Failed"),
                        error.localizedDescription ?: @"");
            return NO;
        }
    } else {
        data = [self.textView.text dataUsingEncoding:NSUTF8StringEncoding];
    }
    NSError *error = nil;
    if (!ZSIPFBWritePreserving(self.path, data, &error)) {
        ZSIPFBAlert(self, ZSIPLoc(@"تعذر الحفظ", @"Save Failed"),
                    error.localizedDescription ?: ZSIPLoc(@"خطأ غير معروف", @"Unknown error"));
        return NO;
    }
    self.dirty = NO;
    self.title = self.path.lastPathComponent;
    self.navigationItem.leftBarButtonItem = nil;
    if (self.state.onChanged) self.state.onChanged();
    ZSIPFBAlert(self, ZSIPLoc(@"تم الحفظ", @"Saved"),
                ZSIPLoc(@"حُفظ الملف داخل IPA وسيظهر في التصدير.", @"The file was saved inside the IPA and will be included in the export."));
    return YES;
}

- (void)findReplace {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"بحث واستبدال", @"Find & Replace")
                         message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.placeholder = ZSIPLoc(@"ابحث عن", @"Find");
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.placeholder = ZSIPLoc(@"استبدل بـ", @"Replace with");
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"التالي", @"Next")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *x) {
        NSString *needle = a.textFields[0].text;
        if (!needle.length) return;
        NSString *hay = weakSelf.textView.text;
        NSUInteger start = NSMaxRange(weakSelf.textView.selectedRange);
        NSRange r = [hay rangeOfString:needle options:NSCaseInsensitiveSearch
                                 range:NSMakeRange(start, hay.length - start)];
        if (r.location == NSNotFound)
            r = [hay rangeOfString:needle options:NSCaseInsensitiveSearch];
        if (r.location == NSNotFound) {
            ZSIPFBAlert(weakSelf, ZSIPLoc(@"لا نتائج", @"No Results"), needle);
        } else {
            weakSelf.textView.selectedRange = r;
            [weakSelf.textView scrollRangeToVisible:r];
            [weakSelf.textView becomeFirstResponder];
        }
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"استبدال الكل", @"Replace All")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *x) {
        NSString *needle = a.textFields[0].text;
        NSString *repl = a.textFields[1].text ?: @"";
        if (!needle.length || weakSelf.readOnlyChunk) return;
        NSUInteger count = [weakSelf.textView.text
            componentsSeparatedByString:needle].count - 1;
        if (!count) {
            ZSIPFBAlert(weakSelf, ZSIPLoc(@"لا نتائج", @"No Results"), needle);
            return;
        }
        weakSelf.textView.text = [weakSelf.textView.text
            stringByReplacingOccurrencesOfString:needle withString:repl];
        [weakSelf textViewDidChange:weakSelf.textView];
        ZSIPFBAlert(weakSelf, ZSIPLoc(@"تم الاستبدال", @"Replaced"),
            [NSString stringWithFormat:ZSIPLoc(@"استُبدل %lu موضعاً. اضغط حفظ لتثبيته.",
                                               @"Replaced %lu places. Tap Save to keep it."),
             (unsigned long)count]);
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                           style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)showMenu:(UIBarButtonItem *)sender {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:self.path.lastPathComponent
                                                                     message:ZSIPFBRel(self.state, self.path)
                                                              preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"تصدير / مشاركة", @"Export / Share")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        UIActivityViewController *share = [[UIActivityViewController alloc]
            initWithActivityItems:@[[NSURL fileURLWithPath:weakSelf.path]]
            applicationActivities:nil];
        share.popoverPresentationController.barButtonItem = sender;
        [weakSelf presentViewController:share animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"فتح Hex", @"Open Hex")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        ZSIPHexVC *vc = [ZSIPHexVC new];
        vc.path = weakSelf.path;
        vc.state = weakSelf.state;
        [weakSelf.navigationController pushViewController:vc animated:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"نسخ المسار", @"Copy Path")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        UIPasteboard.generalPasteboard.string = ZSIPFBRel(weakSelf.state, weakSelf.path);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                               style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}
@end

#pragma mark Hex viewer / editor

@implementation ZSIPHexVC
static const unsigned long long ZSIPHexChunk = 256ULL * 1024;
static const unsigned long long ZSIPHexEditCap = 2ULL * 1024 * 1024;

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.path.lastPathComponent;
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    self.fileSize = [[NSFileManager.defaultManager attributesOfItemAtPath:self.path
                                                                     error:nil][NSFileSize]
                     unsignedLongLongValue];
    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.textView.backgroundColor = ZSTheme.backgroundColor;
    self.textView.textColor = UIColor.labelColor;
    self.textView.editable = NO;
    self.textView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.textView.keyboardDismissMode =
        UIScrollViewKeyboardDismissModeInteractive;
    self.textView.alwaysBounceVertical = YES;
    self.textView.inputAccessoryView =
        ZSIPKeyboardDoneBar(self, @selector(dismissKeyboard));
    [self.view addSubview:self.textView];
    UITapGestureRecognizer *blankTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissKeyboard)];
    blankTap.cancelsTouchesInView = NO;
    blankTap.delegate = self;
    [self.view addGestureRecognizer:blankTap];
    [self rebuildBar];
    [self showChunk];
}

- (void)dismissKeyboard { [self.view endEditing:YES]; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldReceiveTouch:(UITouch *)touch {
    return ZSIPBlankTapShouldDismiss(touch);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)b {
    return YES;
}

- (void)rebuildBar {
    NSMutableArray *items = [NSMutableArray array];
    if (self.fileSize <= ZSIPHexEditCap) {
        [items addObject:[[UIBarButtonItem alloc]
            initWithTitle:self.editMode ? ZSIPLoc(@"حفظ", @"Save") : ZSIPLoc(@"تعديل Hex", @"Edit Hex")
                    style:UIBarButtonItemStyleDone target:self action:@selector(toggleEdit)]];
    }
    if (self.fileSize > ZSIPHexChunk && !self.editMode) {
        UIBarButtonItem *prev = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"chevron.backward"]
                    style:UIBarButtonItemStylePlain target:self action:@selector(prevChunk)];
        prev.enabled = self.offset > 0;
        UIBarButtonItem *next = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"chevron.forward"]
                    style:UIBarButtonItemStylePlain target:self action:@selector(nextChunk)];
        next.enabled = self.offset + ZSIPHexChunk < self.fileSize;
        UIBarButtonItem *jump = [[UIBarButtonItem alloc]
            initWithTitle:ZSIPLoc(@"موضع", @"Offset") style:UIBarButtonItemStylePlain
                   target:self action:@selector(jumpOffset)];
        [items addObjectsFromArray:@[next, jump, prev]];
    }
    self.navigationItem.rightBarButtonItems = items;
}

- (NSData *)readAt:(unsigned long long)off length:(NSUInteger)len {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:self.path];
    if (!h) return nil;
    @try {
        [h seekToFileOffset:off];
        NSData *d = [h readDataOfLength:len];
        [h closeFile];
        return d;
    } @catch (NSException *e) { [h closeFile]; return nil; }
}

- (void)showChunk {
    self.editMode = NO;
    self.textView.editable = NO;
    NSData *data = [self readAt:self.offset length:(NSUInteger)ZSIPHexChunk];
    const uint8_t *b = data.bytes;
    NSMutableString *out = [NSMutableString stringWithFormat:
        @"%@ · %@\n%@: %llu / %llu\n\n",
        self.path.lastPathComponent, ZSIPFBSize(self.fileSize),
        ZSIPLoc(@"الموضع", @"Offset"), self.offset, self.fileSize];
    for (NSUInteger i = 0; i < data.length; i += 16) {
        [out appendFormat:@"%08llX  ", self.offset + i];
        for (NSUInteger j = 0; j < 16; j++) {
            if (i + j < data.length) [out appendFormat:@"%02X ", b[i + j]];
            else [out appendString:@"   "];
            if (j == 7) [out appendString:@" "];
        }
        [out appendString:@" |"];
        for (NSUInteger j = 0; j < 16 && i + j < data.length; j++) {
            uint8_t c = b[i + j];
            [out appendFormat:@"%c", (c >= 32 && c < 127) ? c : '.'];
        }
        [out appendString:@"|\n"];
    }
    if (self.fileSize > ZSIPHexEditCap)
        [out appendFormat:@"\n%@",
            ZSIPLoc(@"ملف كبير: العرض على أجزاء للقراءة، والتعديل بصيغة Hex متاح للملفات حتى 2 MB. صدّر الملف لتعديله كاملاً خارجياً.",
                    @"Large file: paged read-only view; Hex editing is available for files up to 2 MB. Export the file to edit it fully elsewhere.")];
    self.textView.text = out;
    self.textView.contentOffset = CGPointZero;
    [self rebuildBar];
}

- (void)prevChunk {
    self.offset = self.offset > ZSIPHexChunk ? self.offset - ZSIPHexChunk : 0;
    [self showChunk];
}
- (void)nextChunk {
    if (self.offset + ZSIPHexChunk < self.fileSize) self.offset += ZSIPHexChunk;
    [self showChunk];
}
- (void)jumpOffset {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"الانتقال إلى موضع", @"Go to Offset")
                         message:ZSIPLoc(@"رقم عشري أو Hex يبدأ بـ 0x", @"Decimal, or hex starting with 0x")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.keyboardType = UIKeyboardTypeASCIICapable;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"انتقال", @"Go")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *x) {
        NSString *s = ZSIPTrim(a.textFields.firstObject.text);
        unsigned long long v = 0;
        NSScanner *sc = [NSScanner scannerWithString:s];
        if ([s.lowercaseString hasPrefix:@"0x"]) [sc scanHexLongLong:&v];
        else [sc scanUnsignedLongLong:&v];
        weakSelf.offset = MIN(v, weakSelf.fileSize ? weakSelf.fileSize - 1 : 0);
        [weakSelf showChunk];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                           style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)toggleEdit {
    if (!self.editMode) {
        NSData *data = [NSData dataWithContentsOfFile:self.path];
        const uint8_t *b = data.bytes;
        NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 3];
        for (NSUInteger i = 0; i < data.length; i++) {
            [hex appendFormat:@"%02X", b[i]];
            if ((i + 1) % 16 == 0) [hex appendString:@"\n"];
            else if ((i + 1) % 2 == 0) [hex appendString:@" "];
        }
        self.editMode = YES;
        self.textView.editable = YES;
        self.textView.text = hex;
        ZSIPFBAlert(self, ZSIPLoc(@"تعديل Hex", @"Edit Hex"),
            ZSIPLoc(@"عدّل القيم الست عشرية ثم اضغط حفظ. يجب أن يبقى عدد البايتات زوجاً من الخانات، وتغيير الحجم مسموح.",
                    @"Edit the hex values, then tap Save. The digit count must stay even; changing the size is allowed."));
        [self rebuildBar];
        return;
    }
    // Parse hex back, ignoring whitespace.
    NSString *s = self.textView.text;
    NSMutableData *data = [NSMutableData dataWithCapacity:s.length / 2];
    int hi = -1;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        int v = -1;
        if (c >= '0' && c <= '9') v = c - '0';
        else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
        else if (c == ' ' || c == '\n' || c == '\t' || c == '\r') continue;
        else {
            ZSIPFBAlert(self, ZSIPLoc(@"قيمة غير صحيحة", @"Invalid Value"),
                        ZSIPLoc(@"توجد خانة ليست Hex. صححها ثم احفظ.",
                                @"A character is not hex. Fix it, then save."));
            return;
        }
        if (hi < 0) hi = v;
        else {
            uint8_t byte = (uint8_t)((hi << 4) | v);
            [data appendBytes:&byte length:1];
            hi = -1;
        }
    }
    if (hi >= 0) {
        ZSIPFBAlert(self, ZSIPLoc(@"عدد خانات فردي", @"Odd Digit Count"),
                    ZSIPLoc(@"كل بايت يحتاج خانتين Hex.", @"Each byte needs two hex digits."));
        return;
    }
    NSError *error = nil;
    if (!ZSIPFBWritePreserving(self.path, data, &error)) {
        ZSIPFBAlert(self, ZSIPLoc(@"تعذر الحفظ", @"Save Failed"),
                    error.localizedDescription ?: @"");
        return;
    }
    self.fileSize = data.length;
    self.offset = 0;
    if (self.state.onChanged) self.state.onChanged();
    [self showChunk];
    ZSIPFBAlert(self, ZSIPLoc(@"تم الحفظ", @"Saved"),
                ZSIPLoc(@"حُفظ الملف داخل IPA وسيظهر في التصدير.",
                        @"The file was saved inside the IPA and will be included in the export."));
}
@end

#pragma mark Universal preview (image / media / PDF / font / sqlite / archive / info)

@interface ZSIPPreviewVC : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) ZSIPFBState *state;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, assign) BOOL replacing;
@end

@implementation ZSIPPreviewVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.path.lastPathComponent;
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    UIBarButtonItem *share = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                style:UIBarButtonItemStylePlain target:self action:@selector(shareFile:)];
    UIBarButtonItem *replace = [[UIBarButtonItem alloc]
        initWithTitle:ZSIPLoc(@"استبدال", @"Replace") style:UIBarButtonItemStylePlain
               target:self action:@selector(replaceFile)];
    UIBarButtonItem *hex = [[UIBarButtonItem alloc]
        initWithTitle:@"Hex" style:UIBarButtonItemStylePlain
               target:self action:@selector(openHex)];
    self.navigationItem.rightBarButtonItems = @[share, replace, hex];
    [self buildContent];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.playerLayer.frame = self.view.bounds;
}

- (void)shareFile:(UIBarButtonItem *)sender {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:self.path]] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)openHex {
    ZSIPHexVC *vc = [ZSIPHexVC new];
    vc.path = self.path;
    vc.state = self.state;
    [self.navigationController pushViewController:vc animated:YES];
}
- (void)replaceFile {
    self.replacing = YES;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url || !self.replacing) return;
    self.replacing = NO;
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data || !ZSIPFBWritePreserving(self.path, data, &error)) {
        ZSIPFBAlert(self, ZSIPLoc(@"تعذر الاستبدال", @"Replace Failed"),
                    error.localizedDescription ?: ZSIPLoc(@"خطأ غير معروف", @"Unknown error"));
        return;
    }
    if (self.state.onChanged) self.state.onChanged();
    for (UIView *v in [self.view.subviews copy]) [v removeFromSuperview];
    self.player = nil;
    self.playerLayer = nil;
    [self buildContent];
    ZSIPFBAlert(self, ZSIPLoc(@"تم الاستبدال", @"Replaced"),
                ZSIPLoc(@"استُبدل محتوى الملف داخل IPA وسيظهر في التصدير.",
                        @"The file contents were replaced inside the IPA and will be included in the export."));
}

- (UITextView *)textPane:(NSString *)text {
    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    tv.backgroundColor = ZSTheme.backgroundColor;
    tv.textColor = UIColor.labelColor;
    tv.editable = NO;
    tv.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    tv.text = text;
    [self.view addSubview:tv];
    return tv;
}

- (NSString *)infoText {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:self.path error:nil];
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateStyle = NSDateFormatterMediumStyle;
    fmt.timeStyle = NSDateFormatterShortStyle;
    return [NSString stringWithFormat:@"%@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n",
        ZSIPFBRel(self.state, self.path),
        ZSIPLoc(@"الحجم", @"Size"), ZSIPFBSize([attrs[NSFileSize] unsignedLongLongValue]),
        ZSIPLoc(@"النوع", @"Type"), self.path.pathExtension.length ? self.path.pathExtension : @"—",
        ZSIPLoc(@"آخر تعديل", @"Modified"),
            attrs.fileModificationDate ? [fmt stringFromDate:attrs.fileModificationDate] : @"—",
        ZSIPLoc(@"الصلاحيات", @"Permissions"),
            [NSString stringWithFormat:@"%o", [attrs[NSFilePosixPermissions] unsignedIntValue]]];
}

- (void)buildContent {
    NSString *path = self.path;
    // Image
    if (ZSIPFBIsImagePath(path)) {
        UIImage *image = [UIImage imageWithContentsOfFile:path];
        if (image) {
            UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
            scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            scroll.minimumZoomScale = 0.2;
            scroll.maximumZoomScale = 8;
            UIImageView *iv = [[UIImageView alloc] initWithImage:image];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.frame = scroll.bounds;
            iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [scroll addSubview:iv];
            [self.view addSubview:scroll];
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 28)];
            label.textAlignment = NSTextAlignmentCenter;
            label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            label.text = [NSString stringWithFormat:@"%.0f×%.0f · %@",
                          image.size.width * image.scale, image.size.height * image.scale,
                          ZSIPFBSize([[NSFileManager.defaultManager attributesOfItemAtPath:path
                                                                                     error:nil][NSFileSize]
                                      unsignedLongLongValue])];
            label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            [self.view addSubview:label];
            return;
        }
    }
    // Audio / video
    if (ZSIPFBIsAudioPath(path) || ZSIPFBIsVideoPath(path)) {
        self.player = [AVPlayer playerWithURL:[NSURL fileURLWithPath:path]];
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.frame = self.view.bounds;
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [self.view.layer addSublayer:self.playerLayer];
        UIButton *play = [UIButton buttonWithType:UIButtonTypeSystem];
        [play setTitle:ZSIPLoc(@"تشغيل / إيقاف", @"Play / Pause") forState:UIControlStateNormal];
        play.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
        play.frame = CGRectMake(40, self.view.bounds.size.height - 120,
                                self.view.bounds.size.width - 80, 52);
        play.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        [play addTarget:self action:@selector(togglePlay) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:play];
        [self.player play];
        return;
    }
    // PDF / documents via WebKit
    if (ZSIPFBExtIn(path, @[@"pdf", @"doc", @"docx", @"xls", @"xlsx", @"ppt", @"pptx",
                            @"rtf", @"pages", @"numbers", @"key"])) {
        WKWebView *web = [[WKWebView alloc] initWithFrame:self.view.bounds];
        web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [web loadFileURL:[NSURL fileURLWithPath:path]
            allowingReadAccessToURL:[NSURL fileURLWithPath:path.stringByDeletingLastPathComponent]];
        [self.view addSubview:web];
        return;
    }
    // Font preview
    if (ZSIPFBIsFontPath(path)) {
        NSString *preview = [self fontPreviewText];
        if (preview) { [self textPane:preview]; return; }
    }
    // SQLite tables
    if (ZSIPFBIsSQLitePath(path)) {
        NSString *tables = [self sqlitePreviewText];
        if (tables) { [self textPane:tables]; return; }
    }
    // Archive listing
    if (ZSIPFBIsArchivePath(path)) {
        NSString *listing = [self archiveListingText];
        if (listing) { [self textPane:listing]; return; }
    }
    // Final fallback: info + readable strings. Hex is one tap away.
    [self textPane:[NSString stringWithFormat:@"%@\n%@\n\n%@",
        [self infoText],
        ZSIPLoc(@"هذا الملف ثنائي أو بصيغة لا يعرضها النظام مباشرة. اضغط Hex لعرضه وتعديله بايت بايت، أو استبدال لوضع ملف آخر مكانه.",
                @"This file is binary or in a format the system does not display directly. Tap Hex to view and edit it byte by byte, or Replace to put another file in its place."),
        ZSIPFBStringsPreview(path, 512 * 1024)]];
}

- (void)togglePlay {
    if (self.player.rate > 0) [self.player pause];
    else [self.player play];
}

- (NSString *)fontPreviewText {
    NSURL *url = [NSURL fileURLWithPath:self.path];
    NSArray *descriptors = (__bridge_transfer NSArray *)
        CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (!descriptors.count) return nil;
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@\n\n", [self infoText]];
    for (id d in descriptors) {
        CTFontDescriptorRef desc = (__bridge CTFontDescriptorRef)d;
        NSString *name = (__bridge_transfer NSString *)
            CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute);
        NSString *family = (__bridge_transfer NSString *)
            CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute);
        [out appendFormat:@"%@\n%@: %@\n\n%@\nABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n0123456789\n\n",
            name ?: @"—", ZSIPLoc(@"العائلة", @"Family"), family ?: @"—",
            ZSIPLoc(@"معاينة", @"Preview")];
    }
    return out;
}

- (NSString *)archiveListingText {
    struct archive *reader = archive_read_new();
    archive_read_support_filter_all(reader);
    archive_read_support_format_all(reader);
    if (archive_read_open_filename(reader, self.path.fileSystemRepresentation, 65536) != ARCHIVE_OK) {
        archive_read_free(reader);
        return nil;
    }
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@\n%@\n\n",
        [self infoText], ZSIPLoc(@"محتويات الأرشيف", @"Archive contents")];
    struct archive_entry *entry = NULL;
    NSUInteger count = 0;
    while (archive_read_next_header(reader, &entry) == ARCHIVE_OK) {
        const char *raw = archive_entry_pathname_utf8(entry);
        if (!raw) raw = archive_entry_pathname(entry);
        NSString *name = raw ? [NSString stringWithUTF8String:raw] : @"?";
        la_int64_t size = archive_entry_size(entry);
        [out appendFormat:@"%@%@\n", name,
            archive_entry_filetype(entry) == AE_IFDIR ? @"" :
                [NSString stringWithFormat:@"  (%@)", ZSIPFBSize(size > 0 ? (unsigned long long)size : 0)]];
        archive_read_data_skip(reader);
        if (++count >= 2000) {
            [out appendFormat:@"\n%@",
                ZSIPLoc(@"… وعناصر أخرى (يُعرض أول 2000 عنصر)", @"… and more items (first 2000 shown)")];
            break;
        }
    }
    archive_read_close(reader);
    archive_read_free(reader);
    if (!count) return nil;
    [out appendFormat:@"\n\n%@",
        ZSIPLoc(@"لفك الضغط داخل IPA: ارجع للقائمة واضغط مطولاً على الملف ثم «فك الضغط هنا».",
                @"To extract inside the IPA: go back, long-press the file, then choose Extract Here.")];
    return out;
}

- (NSString *)sqlitePreviewText {
    // libsqlite3 is present on iOS but not linked into this app; load it
    // dynamically so a missing symbol degrades to the hex/info fallback.
    void *lib = dlopen("/usr/lib/libsqlite3.dylib", RTLD_NOW);
    if (!lib) return nil;
    typedef int (*OpenFn)(const char *, void **);
    typedef int (*PrepareFn)(void *, const char *, int, void **, const char **);
    typedef int (*StepFn)(void *);
    typedef const unsigned char *(*TextFn)(void *, int);
    typedef int (*ColsFn)(void *);
    typedef int (*FinalizeFn)(void *);
    typedef int (*CloseFn)(void *);
    OpenFn openFn = (OpenFn)dlsym(lib, "sqlite3_open_v2");
    PrepareFn prepFn = (PrepareFn)dlsym(lib, "sqlite3_prepare_v2");
    StepFn stepFn = (StepFn)dlsym(lib, "sqlite3_step");
    TextFn textFn = (TextFn)dlsym(lib, "sqlite3_column_text");
    ColsFn colsFn = (ColsFn)dlsym(lib, "sqlite3_column_count");
    FinalizeFn finFn = (FinalizeFn)dlsym(lib, "sqlite3_finalize");
    CloseFn closeFn = (CloseFn)dlsym(lib, "sqlite3_close");
    if (!openFn || !prepFn || !stepFn || !textFn || !colsFn || !finFn || !closeFn) return nil;
    void *db = NULL;
    // SQLITE_OPEN_READONLY = 1
    typedef int (*OpenV2Fn)(const char *, void **, int, const char *);
    OpenV2Fn openV2 = (OpenV2Fn)openFn;
    if (openV2(self.path.fileSystemRepresentation, &db, 1, NULL) != 0 || !db) return nil;
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@\n%@\n\n",
        [self infoText], ZSIPLoc(@"جداول قاعدة البيانات", @"Database tables")];
    NSMutableArray<NSString *> *tables = [NSMutableArray array];
    void *stmt = NULL;
    const char *sql = "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name";
    if (prepFn(db, sql, -1, &stmt, NULL) == 0) {
        while (stepFn(stmt) == 100) { // SQLITE_ROW
            const unsigned char *t = textFn(stmt, 0);
            if (t) [tables addObject:[NSString stringWithUTF8String:(const char *)t]];
        }
        finFn(stmt);
    }
    for (NSString *table in tables) [out appendFormat:@"• %@\n", table];
    // First rows of the first few tables.
    NSUInteger shown = 0;
    for (NSString *table in tables) {
        if (shown++ >= 5) break;
        NSString *q = [NSString stringWithFormat:@"SELECT * FROM \"%@\" LIMIT 20",
                       [table stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]];
        void *s2 = NULL;
        if (prepFn(db, q.UTF8String, -1, &s2, NULL) != 0) continue;
        [out appendFormat:@"\n== %@ ==\n", table];
        int cols = colsFn(s2);
        NSUInteger rows = 0;
        while (stepFn(s2) == 100 && rows++ < 20) {
            NSMutableArray *vals = [NSMutableArray array];
            for (int c = 0; c < cols; c++) {
                const unsigned char *t = textFn(s2, c);
                [vals addObject:t ? [NSString stringWithUTF8String:(const char *)t] : @"NULL"];
            }
            [out appendFormat:@"%@\n", [vals componentsJoinedByString:@" | "]];
        }
        finFn(s2);
    }
    closeFn(db);
    [out appendFormat:@"\n%@",
        ZSIPLoc(@"عرض للقراءة فقط: أول 20 صفاً من أول 5 جداول. للتعديل صدّر الملف أو استخدم Hex.",
                @"Read-only view: first 20 rows of the first 5 tables. Export the file or use Hex to edit.")];
    return out;
}
@end

#pragma mark File browser


#pragma mark - Smart search inside IPA files (بحث ذكي)

// Build 103: professional smart search. Direct edits (no prior approval
// dialog) with a backup before every edit, a persistent on-disk edit log
// that survives leaving/reopening/restart, history, favorites, example
// chips, progress steps, result cards (confidence + reason + explain +
// open + copy path), multi-edit in one request with per-item log/undo,
// voice dictation (Speech framework), screenshot/file context attachment,
// file-type filter and current-folder vs whole-IPA scope.
// Uses ZSAISendPrompt/ZSAISendPromptWithImage/ZSAIHasAPIKey from ZSAI.h
// (the user's own key stays in Keychain).

#import <Speech/Speech.h>

// Local boundary check, run before anything is sent to the AI: FairPlay /
// decryption, paid-feature unlocking and cheating requests are refused
// here and in the prompt, with a clear message in the UI.
static BOOL ZSIPSmartQueryIsRefused(NSString *query) {
    NSString *q = query.lowercaseString;
    NSArray<NSString *> *blocked = @[
        @"fairplay", @"decrypt", @"فك تشفير", @"فك التشفير", @"كسر حماية",
        @"كسر الحماية", @"تجاوز الحماية", @"فتح المدفوع", @"فتح الميزات المدفوعة",
        @"unlock premium", @"unlock pro", @"paid unlock", @"crack",
        @"غش", @"cheat", @"aimbot", @"wallhack", @"هاك اللعبة",
        @"عملات مجانية", @"free coins", @"free gems", @"شدات مجانية",
    ];
    for (NSString *word in blocked)
        if ([q containsString:word]) return YES;
    return NO;
}

static NSString *ZSIPSmartRefusalMessage(void) {
    return ZSIPLoc(@"لا أستطيع المساعدة في فك تشفير FairPlay أو فتح الميزات المدفوعة أو الغش في الألعاب. أستطيع البحث في ملفات تطبيقك وتعديلها تعديلاً مشروعاً.",
                   @"I can't help with FairPlay decryption, unlocking paid features, or game cheating. I can search your app's files and make legitimate edits.");
}

static NSString *ZSIPSmartTruncate(NSString *text, NSUInteger limit) {
    if (!text.length) return @"";
    if (text.length <= limit) return text;
    return [[text substringToIndex:limit] stringByAppendingString:@"…"];
}

static NSString *ZSIPSmartDateText(NSNumber *epoch) {
    if (!epoch) return @"";
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    return [formatter stringFromDate:
        [NSDate dateWithTimeIntervalSince1970:epoch.doubleValue]];
}

// Persistent store: history + favorites + edit log in Application Support
// as JSON, so nothing is forgotten when leaving the page or restarting
// the app. Edit entries carry the exact file, before/after text, time,
// query and backup path, so each one can be undone later.
static NSString *ZSIPSmartStorePath(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [base stringByAppendingPathComponent:@"DemoStudio"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"SmartSearchStore.json"];
}

typedef NS_ENUM(NSInteger, ZSIPSmartSection) {
    ZSIPSmartSectionResults = 0,
    ZSIPSmartSectionFavorites,
    ZSIPSmartSectionHistory,
    ZSIPSmartSectionLatestEdits,
    ZSIPSmartSectionLog,
    ZSIPSmartSectionEmpty,
};

@interface ZSIPSmartSearchVC : UITableViewController
    <UITextFieldDelegate, PHPickerViewControllerDelegate,
     UIDocumentPickerDelegate, UIGestureRecognizerDelegate>
- (instancetype)initWithState:(ZSIPFBState *)state;
@property (nonatomic, strong) ZSIPFBState *state;
// Folder the browser was showing when smart search opened (scope toggle).
@property (nonatomic, copy) NSString *currentFolderPath;
// YES when this instance is the full persistent edit-log page.
@property (nonatomic, assign) BOOL logMode;
// Opens a verified in-root path (browser supplies item/open logic);
// match is an exact snippet to highlight in the text editor, or nil.
@property (nonatomic, copy) void (^onOpen)(NSString *path, NSString *match);
@property (nonatomic, strong) UITextField *queryField;
@property (nonatomic, strong) UIButton *searchButton;
@property (nonatomic, strong) UIButton *micButton;
@property (nonatomic, strong) UIButton *attachButton;
@property (nonatomic, strong) UIButton *attachmentButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *stepsLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UISegmentedControl *scopeControl;
@property (nonatomic, strong) UISegmentedControl *filterControl;
@property (nonatomic, strong) NSArray<NSDictionary *> *results;
@property (nonatomic, strong) NSArray<NSString *> *exampleQueries;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *history;
@property (nonatomic, strong) NSMutableArray<NSString *> *favorites;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *editLog;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, copy) NSString *lastQuery;
@property (nonatomic, strong) NSData *attachedImageJPEG;
@property (nonatomic, copy) NSString *attachedName;
@property (nonatomic, copy) NSString *attachedText;
// Voice dictation
@property (nonatomic, strong) SFSpeechRecognizer *recognizer;
@property (nonatomic, strong) AVAudioEngine *audioEngine;
@property (nonatomic, strong) SFSpeechAudioBufferRecognitionRequest *recognitionRequest;
@property (nonatomic, strong) SFSpeechRecognitionTask *recognitionTask;
@property (nonatomic, assign) BOOL recording;
@end

@implementation ZSIPSmartSearchVC

- (instancetype)initWithState:(ZSIPFBState *)state {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _state = state;
        _results = @[];
        _history = [NSMutableArray array];
        _favorites = [NSMutableArray array];
        _editLog = [NSMutableArray array];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.logMode
        ? ZSIPLoc(@"سجل التعديلات", @"Edit Log")
        : ZSIPLoc(@"بحث ذكي", @"Smart Search");
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.tableView.keyboardDismissMode =
        UIScrollViewKeyboardDismissModeInteractive;
    UITapGestureRecognizer *blankTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(dismissKeyboard)];
    blankTap.cancelsTouchesInView = NO;
    blankTap.delegate = self;
    [self.view addGestureRecognizer:blankTap];
    [self loadStore];
    if (!self.logMode) {
        UIBarButtonItem *log = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"clock.arrow.circlepath"]
                    style:UIBarButtonItemStylePlain
                   target:self action:@selector(showEditLog)];
        log.accessibilityLabel = ZSIPLoc(@"سجل التعديلات", @"Edit Log");
        self.navigationItem.rightBarButtonItem = log;
    }
    [self buildHeader];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Pick up log/history changes made on the pushed log page.
    [self loadStore];
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.recording) [self stopVoice];
}

#pragma mark Persistent store

- (void)loadStore {
    NSData *data = [NSData dataWithContentsOfFile:ZSIPSmartStorePath()];
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data
                                                        options:0 error:nil] : nil;
    NSDictionary *store = [parsed isKindOfClass:NSDictionary.class] ? parsed : @{};
    NSMutableArray *history = [NSMutableArray array];
    for (id item in ([store[@"history"] isKindOfClass:NSArray.class]
                     ? store[@"history"] : @[]))
        if ([item isKindOfClass:NSDictionary.class] &&
            [item[@"query"] isKindOfClass:NSString.class])
            [history addObject:item];
    self.history = history;
    NSMutableArray *favorites = [NSMutableArray array];
    for (id item in ([store[@"favorites"] isKindOfClass:NSArray.class]
                     ? store[@"favorites"] : @[]))
        if ([item isKindOfClass:NSString.class] && [item length])
            [favorites addObject:item];
    self.favorites = favorites;
    NSMutableArray *edits = [NSMutableArray array];
    for (id item in ([store[@"edits"] isKindOfClass:NSArray.class]
                     ? store[@"edits"] : @[]))
        if ([item isKindOfClass:NSDictionary.class])
            [edits addObject:[item mutableCopy]];
    self.editLog = edits;
    if (self.history.count) self.lastQuery = self.history.firstObject[@"query"];
}

- (void)saveStore {
    if (self.history.count > 30)
        [self.history removeObjectsInRange:
            NSMakeRange(30, self.history.count - 30)];
    if (self.editLog.count > 200)
        [self.editLog removeObjectsInRange:
            NSMakeRange(200, self.editLog.count - 200)];
    NSDictionary *store = @{@"history": self.history ?: @[],
                            @"favorites": self.favorites ?: @[],
                            @"edits": self.editLog ?: @[]};
    NSData *data = [NSJSONSerialization dataWithJSONObject:store
                                                   options:0 error:nil];
    if (data) [data writeToFile:ZSIPSmartStorePath() atomically:YES];
}

- (void)recordHistory:(NSString *)query {
    NSMutableArray *kept = [NSMutableArray array];
    for (NSDictionary *item in self.history)
        if (![item[@"query"] isEqualToString:query]) [kept addObject:item];
    [kept insertObject:@{@"query": query,
                         @"date": @([NSDate.date timeIntervalSince1970])}
               atIndex:0];
    self.history = kept;
    self.lastQuery = query;
    [self saveStore];
}

#pragma mark Header UI

- (UIButton *)chipWithTitle:(NSString *)title icon:(NSString *)icon
                   selector:(SEL)selector tag:(NSInteger)tag {
    UIButton *chip = [UIButton buttonWithType:UIButtonTypeSystem];
    [chip setTitle:title forState:UIControlStateNormal];
    if (icon.length)
        [chip setImage:[UIImage systemImageNamed:icon]
              forState:UIControlStateNormal];
    chip.titleLabel.font = [UIFont systemFontOfSize:13.5
                                             weight:UIFontWeightMedium];
    chip.tintColor = [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    chip.backgroundColor = UIColor.secondarySystemBackgroundColor;
    chip.layer.cornerRadius = 18;
    chip.clipsToBounds = YES;
    chip.tag = tag;
    chip.contentEdgeInsets = UIEdgeInsetsMake(6, 14, 6, 14);
    chip.translatesAutoresizingMaskIntoConstraints = NO;
    [chip addTarget:self action:selector
        forControlEvents:UIControlEventTouchUpInside];
    return chip;
}

- (UIScrollView *)chipRowWithChips:(NSArray<UIButton *> *)chips {
    UIScrollView *scroll = [UIScrollView new];
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:row];
    for (UIButton *chip in chips) [row addArrangedSubview:chip];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [row.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [row.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [row.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor],
        [scroll.heightAnchor constraintEqualToConstant:40],
    ]];
    for (UIButton *chip in chips)
        [chip.heightAnchor constraintEqualToConstant:36].active = YES;
    return scroll;
}

- (UILabel *)smallLabel:(NSString *)text {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = UIColor.secondaryLabelColor;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (void)buildHeader {
    NSString *savedQuery = self.queryField.text;
    NSInteger savedScope = self.scopeControl ? self.scopeControl.selectedSegmentIndex : 0;
    NSInteger savedFilter = self.filterControl ? self.filterControl.selectedSegmentIndex : 0;
    CGFloat width = self.tableView.bounds.size.width;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 300)];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:header.topAnchor constant:10],
        [stack.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
    ]];

    if (self.logMode) {
        UILabel *intro = [UILabel new];
        intro.text = ZSIPLoc(@"كل تعديل نفّذه البحث الذكي محفوظ هنا بالضبط: الملف والقيمة قبل وبعد والوقت. يبقى السجل بعد الخروج وإعادة فتح التطبيق، ويمكنك التراجع عن أي تعديل أو تصدير تقرير به.",
                              @"Every edit smart search made is kept here exactly: file, value before and after, and time. The log survives leaving and reopening the app, and you can undo any edit or export a report.");
        intro.font = [UIFont systemFontOfSize:13];
        intro.textColor = UIColor.secondaryLabelColor;
        intro.numberOfLines = 0;
        intro.translatesAutoresizingMaskIntoConstraints = NO;
        [stack addArrangedSubview:intro];
        [stack addArrangedSubview:[self chipRowWithChips:@[
            [self chipWithTitle:ZSIPLoc(@"تراجع الكل", @"Undo All")
                           icon:@"arrow.uturn.backward"
                       selector:@selector(undoAllEdits) tag:0],
            [self chipWithTitle:ZSIPLoc(@"تصدير تقرير التعديلات", @"Export Edit Report")
                           icon:@"square.and.arrow.up"
                       selector:@selector(exportReport) tag:0],
        ]]];
        [self finishHeader:header stack:stack width:width];
        return;
    }

    UILabel *intro = [UILabel new];
    intro.text = ZSIPLoc(@"اكتب بالعربية ما الذي تبحث عنه أو تريد تعديله داخل ملفات هذا التطبيق. إذا طلبت تعديلاً سيُنفَّذ مباشرة مع نسخة احتياطية وسجل محفوظ يمكنك التراجع منه. تُرسل أسماء الملفات ومقتطفات قصيرة فقط (وأي مرفق تختاره) إلى خدمة الذكاء الاصطناعي التي ضبطتها بمفتاحك.",
                          @"Describe in Arabic or English what to find or change inside this app's files. If you ask for a change it is applied directly, with a backup and a saved log you can undo from. Only file names and short snippets (plus any attachment you choose) are sent to the AI service you configured with your own key.");
    intro.font = [UIFont systemFontOfSize:13];
    intro.textColor = UIColor.secondaryLabelColor;
    intro.numberOfLines = 0;
    intro.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:intro];

    // Query row: field + voice dictation + attach context.
    UIStackView *queryRow = [UIStackView new];
    queryRow.axis = UILayoutConstraintAxisHorizontal;
    queryRow.spacing = 8;
    queryRow.alignment = UIStackViewAlignmentFill;
    queryRow.translatesAutoresizingMaskIntoConstraints = NO;
    self.queryField = [UITextField new];
    self.queryField.placeholder = ZSIPLoc(@"مثال: أين ملف اللغة العربية؟", @"Example: where is the Arabic language file?");
    self.queryField.text = savedQuery;
    self.queryField.borderStyle = UITextBorderStyleRoundedRect;
    self.queryField.font = [UIFont systemFontOfSize:16];
    self.queryField.returnKeyType = UIReturnKeySearch;
    self.queryField.delegate = self;
    self.queryField.inputAccessoryView =
        ZSIPKeyboardDoneBar(self, @selector(dismissKeyboard));
    self.queryField.translatesAutoresizingMaskIntoConstraints = NO;
    [queryRow addArrangedSubview:self.queryField];
    self.micButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.micButton setImage:[UIImage systemImageNamed:@"mic.fill"]
                    forState:UIControlStateNormal];
    self.micButton.tintColor =
        [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    self.micButton.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.micButton.layer.cornerRadius = 12;
    self.micButton.clipsToBounds = YES;
    self.micButton.accessibilityLabel =
        ZSIPLoc(@"إملاء صوتي", @"Voice Dictation");
    self.micButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.micButton addTarget:self action:@selector(toggleVoice)
             forControlEvents:UIControlEventTouchUpInside];
    [queryRow addArrangedSubview:self.micButton];
    self.attachButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.attachButton setImage:[UIImage systemImageNamed:@"paperclip"]
                       forState:UIControlStateNormal];
    self.attachButton.tintColor =
        [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    self.attachButton.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.attachButton.layer.cornerRadius = 12;
    self.attachButton.clipsToBounds = YES;
    self.attachButton.accessibilityLabel =
        ZSIPLoc(@"إرفاق صورة أو ملف", @"Attach Image or File");
    self.attachButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.attachButton addTarget:self action:@selector(attachTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [queryRow addArrangedSubview:self.attachButton];
    [stack addArrangedSubview:queryRow];
    [NSLayoutConstraint activateConstraints:@[
        [queryRow.heightAnchor constraintEqualToConstant:48],
        [self.micButton.widthAnchor constraintEqualToConstant:48],
        [self.attachButton.widthAnchor constraintEqualToConstant:48],
    ]];

    self.attachmentButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.attachmentButton.titleLabel.font = [UIFont systemFontOfSize:13];
    self.attachmentButton.contentHorizontalAlignment =
        UIControlContentHorizontalAlignmentLeading;
    self.attachmentButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.attachmentButton addTarget:self action:@selector(clearAttachment)
                    forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.attachmentButton];
    [self updateAttachmentUI];

    // Ready examples (tap fills the field; nothing runs until you search).
    NSArray<NSArray<NSString *> *> *examples = @[
        @[@"أين ملف اللغة العربية؟", @"Where is the Arabic language file?"],
        @[@"أين إعدادات الإشعارات؟", @"Where are the notification settings?"],
        @[@"ابحث عن رابط الموقع داخل الملفات", @"Find the website URL inside the files"],
        @[@"غيّر اسم التطبيق الظاهر إلى Demo", @"Change the displayed app name to Demo"],
        @[@"غيّر رقم الإصدار إلى 2.0", @"Change the version number to 2.0"],
        @[@"أين ملف الألوان والمظهر؟", @"Where is the colors and appearance file?"],
    ];
    NSMutableArray<NSString *> *queries = [NSMutableArray array];
    NSMutableArray<UIButton *> *chips = [NSMutableArray array];
    NSInteger tag = 0;
    for (NSArray<NSString *> *pair in examples) {
        NSString *query = ZSIPLoc(pair[0], pair[1]);
        [queries addObject:query];
        [chips addObject:[self chipWithTitle:query icon:@"sparkles"
                                    selector:@selector(exampleTapped:)
                                         tag:tag++]];
    }
    self.exampleQueries = queries;
    [stack addArrangedSubview:[self chipRowWithChips:chips]];

    [stack addArrangedSubview:
        [self smallLabel:ZSIPLoc(@"نطاق البحث", @"Search Scope")]];
    self.scopeControl = [[UISegmentedControl alloc] initWithItems:@[
        ZSIPLoc(@"كل ملفات IPA", @"Whole IPA"),
        ZSIPLoc(@"المجلد الحالي", @"Current Folder"),
    ]];
    self.scopeControl.selectedSegmentIndex = savedScope;
    self.scopeControl.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:self.scopeControl];
    [self.scopeControl.heightAnchor constraintEqualToConstant:34].active = YES;

    [stack addArrangedSubview:
        [self smallLabel:ZSIPLoc(@"نوع الملفات", @"File Type")]];
    self.filterControl = [[UISegmentedControl alloc] initWithItems:@[
        ZSIPLoc(@"الكل", @"All"),
        ZSIPLoc(@"نصوص", @"Text"),
        ZSIPLoc(@"صور", @"Images"),
        ZSIPLoc(@"إعدادات", @"Config"),
        ZSIPLoc(@"أخرى", @"Other"),
    ]];
    self.filterControl.selectedSegmentIndex = savedFilter;
    self.filterControl.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:self.filterControl];
    [self.filterControl.heightAnchor constraintEqualToConstant:34].active = YES;

    self.searchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.searchButton setTitle:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                       forState:UIControlStateNormal];
    [self.searchButton setImage:[UIImage systemImageNamed:@"sparkles"]
                       forState:UIControlStateNormal];
    self.searchButton.titleLabel.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.searchButton.tintColor = UIColor.whiteColor;
    self.searchButton.backgroundColor =
        [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    self.searchButton.layer.cornerRadius = 13;
    self.searchButton.clipsToBounds = YES;
    self.searchButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.searchButton addTarget:self action:@selector(runSmartSearch)
                forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.searchButton];
    [self.searchButton.heightAnchor constraintEqualToConstant:50].active = YES;

    self.stepsLabel = [UILabel new];
    self.stepsLabel.font = [UIFont systemFontOfSize:13
                                              weight:UIFontWeightSemibold];
    self.stepsLabel.textColor = UIColor.secondaryLabelColor;
    self.stepsLabel.textAlignment = NSTextAlignmentCenter;
    self.stepsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:self.stepsLabel];
    [self updateSteps:0];

    UIStackView *statusRow = [UIStackView new];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 8;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [statusRow addArrangedSubview:self.spinner];
    self.statusLabel = [UILabel new];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.numberOfLines = 2;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [statusRow addArrangedSubview:self.statusLabel];
    [stack addArrangedSubview:statusRow];
    [statusRow.heightAnchor constraintGreaterThanOrEqualToConstant:24].active = YES;

    [stack addArrangedSubview:[self chipRowWithChips:@[
        [self chipWithTitle:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                       icon:@"clock.arrow.circlepath"
                   selector:@selector(showEditLog) tag:0],
        [self chipWithTitle:ZSIPLoc(@"تكرار آخر طلب", @"Repeat Last Request")
                       icon:@"arrow.clockwise"
                   selector:@selector(repeatLast) tag:0],
        [self chipWithTitle:ZSIPLoc(@"حفظ كمفضلة", @"Save as Favorite")
                       icon:@"star"
                   selector:@selector(saveFavorite) tag:0],
        [self chipWithTitle:ZSIPLoc(@"تراجع آخر تعديل", @"Undo Last Edit")
                       icon:@"arrow.uturn.backward"
                   selector:@selector(undoLastFromLog) tag:0],
        [self chipWithTitle:ZSIPLoc(@"تراجع الكل", @"Undo All")
                       icon:@"arrow.uturn.backward.circle"
                   selector:@selector(undoAllEdits) tag:0],
        [self chipWithTitle:ZSIPLoc(@"تصدير تقرير التعديلات", @"Export Edit Report")
                       icon:@"square.and.arrow.up"
                   selector:@selector(exportReport) tag:0],
        [self chipWithTitle:ZSIPLoc(@"مسح التاريخ", @"Clear History")
                       icon:@"trash"
                   selector:@selector(clearHistory) tag:0],
    ]]];
    [self finishHeader:header stack:stack width:width];
}

- (void)finishHeader:(UIView *)header stack:(UIStackView *)stack
               width:(CGFloat)width {
    [header layoutIfNeeded];
    CGSize fitting = [stack systemLayoutSizeFittingSize:
        CGSizeMake(width - 32, UILayoutFittingCompressedSize.height)
        withHorizontalFittingPriority:UILayoutPriorityRequired
              verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    header.frame = CGRectMake(0, 0, width, fitting.height + 20);
    [stack.bottomAnchor constraintEqualToAnchor:header.bottomAnchor
                                       constant:-10].active = YES;
    self.tableView.tableHeaderView = header;
}

- (void)exampleTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.exampleQueries.count)
        return;
    self.queryField.text = self.exampleQueries[sender.tag];
    [self.queryField becomeFirstResponder];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self runSmartSearch];
    return YES;
}

- (void)dismissKeyboard { [self.view endEditing:YES]; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldReceiveTouch:(UITouch *)touch {
    return ZSIPBlankTapShouldDismiss(touch);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)b {
    return YES;
}

// step: 0 idle, 1 indexing, 2 searching (AI), 3 editing, 4 done.
- (void)updateSteps:(NSInteger)step {
    NSArray<NSString *> *names = @[
        ZSIPLoc(@"الفهرسة", @"Indexing"),
        ZSIPLoc(@"البحث", @"Searching"),
        ZSIPLoc(@"التعديل", @"Editing"),
    ];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        NSString *mark = step == 4 || step > i + 1 ? @"✓"
            : (step == i + 1 ? @"●" : @"○");
        [parts addObject:[NSString stringWithFormat:@"%@ %@", mark, names[i]]];
    }
    self.stepsLabel.text = [parts componentsJoinedByString:
        ZSIPEnglish() ? @"   →   " : @"   ←   "];
}

- (void)setBusy:(BOOL)busy status:(NSString *)status step:(NSInteger)step {
    self.busy = busy;
    self.searchButton.enabled = !busy;
    self.searchButton.alpha = busy ? 0.55 : 1.0;
    if (busy) [self.spinner startAnimating]; else [self.spinner stopAnimating];
    self.statusLabel.text = status;
    [self updateSteps:step];
}

- (void)showMessage:(NSString *)title message:(NSString *)message {
    ZSIPFBAlert(self, title, message);
}

- (BOOL)aiConfiguredOrShowMessage {
    if (ZSAIHasAPIKey()) return YES;
    [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
              message:ZSIPLoc(@"الذكاء الاصطناعي غير مضبوط بعد. أضف مفتاح API الخاص بك في إعدادات الذكاء الاصطناعي ثم حاول مرة أخرى.",
                               @"AI is not set up yet. Add your API key in AI Settings, then try again.")];
    return NO;
}

#pragma mark Voice dictation

- (void)toggleVoice {
    if (self.recording) { [self stopVoice]; return; }
    __weak typeof(self) weakSelf = self;
    [SFSpeechRecognizer requestAuthorization:
        ^(SFSpeechRecognizerAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (status != SFSpeechRecognizerAuthorizationStatusAuthorized) {
                [self showMessage:ZSIPLoc(@"إملاء صوتي", @"Voice Dictation")
                          message:ZSIPLoc(@"لم يُمنح إذن التعرف على الكلام، فلا يمكن الإملاء الصوتي. يمكنك تفعيله من إعدادات الآيفون، أو الكتابة يدوياً.",
                                           @"Speech recognition permission was not granted, so dictation is unavailable. Enable it in iPhone Settings, or type instead.")];
                return;
            }
            [AVAudioSession.sharedInstance requestRecordPermission:
                ^(BOOL granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) return;
                    if (!granted) {
                        [strongSelf showMessage:
                            ZSIPLoc(@"إملاء صوتي", @"Voice Dictation")
                            message:ZSIPLoc(@"لم يُمنح إذن الميكروفون، فلا يمكن الإملاء الصوتي. يمكنك تفعيله من إعدادات الآيفون، أو الكتابة يدوياً.",
                                             @"Microphone permission was not granted, so dictation is unavailable. Enable it in iPhone Settings, or type instead.")];
                        return;
                    }
                    [strongSelf startVoice];
                });
            }];
        });
    }];
}

- (void)startVoice {
    NSArray<NSString *> *locales = ZSIPEnglish()
        ? @[@"en-US", @"ar-IQ", @"ar-SA"] : @[@"ar-IQ", @"ar-SA", @"en-US"];
    SFSpeechRecognizer *recognizer = nil;
    for (NSString *identifier in locales) {
        recognizer = [[SFSpeechRecognizer alloc]
            initWithLocale:[NSLocale localeWithLocaleIdentifier:identifier]];
        if (recognizer && recognizer.isAvailable) break;
        recognizer = nil;
    }
    if (!recognizer) {
        [self showMessage:ZSIPLoc(@"إملاء صوتي", @"Voice Dictation")
                  message:ZSIPLoc(@"التعرف على الكلام غير متاح حالياً على هذا الجهاز أو بهذه اللغة. اكتب طلبك يدوياً.",
                                   @"Speech recognition is not available right now on this device or in this language. Type your request instead.")];
        return;
    }
    self.recognizer = recognizer;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryRecord
                    mode:AVAudioSessionModeMeasurement
                 options:AVAudioSessionCategoryOptionDuckOthers error:&error];
    [session setActive:YES withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                 error:&error];
    self.audioEngine = [AVAudioEngine new];
    self.recognitionRequest = [SFSpeechAudioBufferRecognitionRequest new];
    self.recognitionRequest.shouldReportPartialResults = YES;
    __weak typeof(self) weakSelf = self;
    self.recognitionTask = [recognizer
        recognitionTaskWithRequest:self.recognitionRequest
                     resultHandler:^(SFSpeechRecognitionResult *result,
                                     NSError *taskError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (result.bestTranscription.formattedString.length)
                self.queryField.text =
                    result.bestTranscription.formattedString;
            if (taskError && self.recording) {
                [self stopVoice];
                self.statusLabel.text = ZSIPLoc(
                    @"توقف الإملاء الصوتي. يمكنك المحاولة مرة أخرى أو الكتابة يدوياً.",
                    @"Dictation stopped. Try again or type instead.");
            } else if (result.isFinal) {
                [self stopVoice];
            }
        });
    }];
    AVAudioInputNode *input = self.audioEngine.inputNode;
    AVAudioFormat *format = [input outputFormatForBus:0];
    SFSpeechAudioBufferRecognitionRequest *request = self.recognitionRequest;
    [input installTapOnBus:0 bufferSize:1024 format:format
                     block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        [request appendAudioPCMBuffer:buffer];
    }];
    [self.audioEngine prepare];
    if (![self.audioEngine startAndReturnError:&error]) {
        [input removeTapOnBus:0];
        [self.recognitionTask cancel];
        self.recognitionTask = nil;
        [self showMessage:ZSIPLoc(@"إملاء صوتي", @"Voice Dictation")
                  message:error.localizedDescription ?:
            ZSIPLoc(@"تعذر بدء الميكروفون.", @"The microphone could not start.")];
        return;
    }
    self.recording = YES;
    self.micButton.tintColor = UIColor.systemRedColor;
    self.statusLabel.text = ZSIPLoc(
        @"جارٍ الاستماع… تحدث الآن، واضغط الميكروفون للإيقاف.",
        @"Listening… speak now, tap the microphone to stop.");
}

- (void)stopVoice {
    if (self.audioEngine.isRunning) {
        [self.audioEngine stop];
        [self.audioEngine.inputNode removeTapOnBus:0];
    }
    [self.recognitionRequest endAudio];
    [self.recognitionTask cancel];
    self.recognitionTask = nil;
    self.recognitionRequest = nil;
    self.audioEngine = nil;
    self.recording = NO;
    self.micButton.tintColor =
        [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    [AVAudioSession.sharedInstance setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
              error:nil];
}

#pragma mark Attachment context (screenshot / file)

- (void)updateAttachmentUI {
    BOOL has = self.attachedName.length > 0;
    self.attachmentButton.hidden = !has;
    if (has)
        [self.attachmentButton setTitle:[NSString stringWithFormat:
            ZSIPLoc(@"مرفق: %@ — اضغط للإزالة", @"Attached: %@ — tap to remove"),
            self.attachedName] forState:UIControlStateNormal];
}

- (void)clearAttachment {
    self.attachedImageJPEG = nil;
    self.attachedText = nil;
    self.attachedName = nil;
    [self buildHeader];
}

- (void)attachTapped {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"إرفاق سياق", @"Attach Context")
                         message:ZSIPLoc(@"الصورة أو نص الملف يُرسل مع طلبك إلى خدمة الذكاء الاصطناعي التي ضبطتها.",
                                          @"The image or file text is sent with your request to the AI service you configured.")
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"صورة أو لقطة شاشة", @"Image or Screenshot")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        PHPickerConfiguration *config = [PHPickerConfiguration new];
        config.selectionLimit = 1;
        config.filter = PHPickerFilter.imagesFilter;
        PHPickerViewController *picker = [[PHPickerViewController alloc]
            initWithConfiguration:config];
        picker.delegate = weakSelf;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"ملف نصي", @"Text File")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeText, UTTypeData]
                                    asCopy:YES];
        picker.delegate = weakSelf;
        picker.allowsMultipleSelection = NO;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }]];
    if (self.attachedName.length)
        [sheet addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"إزالة المرفق", @"Remove Attachment")
                      style:UIAlertActionStyleDestructive
                    handler:^(UIAlertAction *action) {
            [weakSelf clearAttachment];
        }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                  style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.attachButton;
    sheet.popoverPresentationController.sourceRect = self.attachButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    __weak typeof(self) weakSelf = self;
    [provider loadObjectOfClass:UIImage.class
              completionHandler:^(__kindof id<NSItemProviderReading> object,
                                  NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            UIImage *image = [object isKindOfClass:UIImage.class] ? object : nil;
            if (!image) {
                [self showMessage:ZSIPLoc(@"إرفاق سياق", @"Attach Context")
                          message:ZSIPLoc(@"تعذر قراءة هذه الصورة.",
                                           @"This image could not be read.")];
                return;
            }
            CGFloat maxSide = 1280;
            CGFloat scale = MIN(1.0, maxSide /
                MAX(image.size.width, image.size.height));
            UIImage *scaled = image;
            if (scale < 1.0) {
                CGSize size = CGSizeMake(image.size.width * scale,
                                         image.size.height * scale);
                UIGraphicsImageRenderer *renderer =
                    [[UIGraphicsImageRenderer alloc] initWithSize:size];
                scaled = [renderer imageWithActions:
                    ^(UIGraphicsImageRendererContext *context) {
                    [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
                }];
            }
            self.attachedImageJPEG = UIImageJPEGRepresentation(scaled, 0.8);
            self.attachedText = nil;
            self.attachedName = ZSIPLoc(@"صورة / لقطة شاشة",
                                         @"Image / screenshot");
            [self buildHeader];
        });
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (data.length > 256 * 1024)
        data = [data subdataWithRange:NSMakeRange(0, 256 * 1024)];
    NSString *text = data ? [[NSString alloc] initWithData:data
        encoding:NSUTF8StringEncoding] : nil;
    if (!text.length) {
        [self showMessage:ZSIPLoc(@"إرفاق سياق", @"Attach Context")
                  message:ZSIPLoc(@"هذا الملف ليس نصاً قابلاً للقراءة، فلم يُرفق.",
                                   @"This file is not readable text, so it was not attached.")];
        return;
    }
    self.attachedText = ZSIPSmartTruncate(text, 32000);
    self.attachedImageJPEG = nil;
    self.attachedName = url.lastPathComponent;
    [self buildHeader];
}

#pragma mark History / favorites actions

- (void)repeatLast {
    NSString *query = self.lastQuery.length ? self.lastQuery
        : self.history.firstObject[@"query"];
    if (!query.length) {
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPLoc(@"لا يوجد طلب سابق بعد.",
                                   @"There is no previous request yet.")];
        return;
    }
    self.queryField.text = query;
    [self runSmartSearch];
}

- (void)saveFavorite {
    NSString *query = ZSIPTrim(self.queryField.text);
    if (!query.length) {
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPLoc(@"اكتب طلباً أولاً ثم احفظه كمفضلة.",
                                   @"Write a request first, then save it as a favorite.")];
        return;
    }
    if (![self.favorites containsObject:query]) {
        [self.favorites insertObject:query atIndex:0];
        [self saveStore];
        [self.tableView reloadData];
    }
    self.statusLabel.text = ZSIPLoc(@"حُفظ الطلب في المفضلة.",
                                     @"Saved to favorites.");
}

- (void)clearHistory {
    if (!self.history.count) {
        self.statusLabel.text = ZSIPLoc(@"التاريخ فارغ أصلاً.",
                                         @"History is already empty.");
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"مسح التاريخ", @"Clear History")
                         message:ZSIPLoc(@"سيُمسح تاريخ البحث فقط. سجل التعديلات والمفضلة يبقيان كما هما.",
                                          @"Only search history is cleared. The edit log and favorites stay as they are.")
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"مسح التاريخ", @"Clear History")
                  style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *action) {
        weakSelf.history = [NSMutableArray array];
        weakSelf.lastQuery = nil;
        [weakSelf saveStore];
        [weakSelf.tableView reloadData];
    }]];
    [alert addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                  style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showEditLog {
    ZSIPSmartSearchVC *vc = [[ZSIPSmartSearchVC alloc]
        initWithState:self.state];
    vc.logMode = YES;
    vc.currentFolderPath = self.currentFolderPath;
    vc.onOpen = self.onOpen;
    [self.navigationController pushViewController:vc animated:YES];
}

#pragma mark Local index (async, capped)

// Builds candidate dictionaries {path(rel), full, size, score, snippet}
// from real files only. Caps: 8000 entries walked, 3000 text files read,
// 512 KB per file, 64 MB total read, 120 candidates sent to the AI.
// scopePath is the whole extracted root or the current folder only;
// filter: 0 all, 1 text, 2 images, 3 config, 4 other.
- (NSArray<NSDictionary *> *)indexCandidatesForQuery:(NSString *)query
                                          generation:(NSUInteger)generation
                                           scopePath:(NSString *)scopePath
                                              filter:(NSInteger)filter {
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *token in [query.lowercaseString
             componentsSeparatedByCharactersInSet:
                 [NSCharacterSet characterSetWithCharactersInString:
                     @" \t\n،,.؟?؛;:«»\"'()[]{}"]])
        if (token.length >= 3) [tokens addObject:token];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:scopePath];
    NSMutableArray<NSDictionary *> *pool = [NSMutableArray array];
    NSUInteger walked = 0, textRead = 0;
    unsigned long long bytesRead = 0;
    NSString *relInScope;
    while ((relInScope = [e nextObject])) {
        if (generation != self.generation) return nil;
        if (++walked > 8000) break;
        @autoreleasepool {
            NSString *full = [scopePath stringByAppendingPathComponent:relInScope];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
            NSString *rel = ZSIPFBRel(self.state, full);
            BOOL config = ZSIPFBExtIn(full, @[@"plist", @"strings",
                @"stringsdict", @"json", @"xml", @"ini", @"cfg", @"conf",
                @"yaml", @"yml", @"toml"]);
            BOOL textLike = ZSIPFBIsTextPath(full) || config;
            BOOL image = ZSIPFBIsImagePath(full);
            if (filter == 1 && !textLike) continue;
            if (filter == 2 && !image) continue;
            if (filter == 3 && !config) continue;
            if (filter == 4 && (textLike || image)) continue;
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            NSString *lowerRel = rel.lowercaseString;
            NSString *lowerName = rel.lastPathComponent.lowercaseString;
            NSInteger score = 0;
            for (NSString *token in tokens) {
                if ([lowerName containsString:token]) score += 10;
                else if ([lowerRel containsString:token]) score += 5;
            }
            if (config) score += 3;
            if ([lowerName isEqualToString:@"info.plist"]) score += 6;
            NSUInteger depth = [rel componentsSeparatedByString:@"/"].count;
            if (depth <= 3) score += 1;

            NSString *snippet = @"";
            if (textLike && size <= 512 * 1024 && textRead < 3000 &&
                bytesRead < 64ULL * 1024 * 1024) {
                textRead++;
                bytesRead += size;
                NSData *data = [NSData dataWithContentsOfFile:full];
                NSString *text = nil;
                if (data && ZSIPFBExtIn(full, @[@"plist", @"strings", @"stringsdict"])) {
                    id plist = [NSPropertyListSerialization
                        propertyListWithData:data options:NSPropertyListImmutable
                                      format:nil error:nil];
                    if (plist) {
                        NSData *xml = [NSPropertyListSerialization
                            dataWithPropertyList:plist
                                          format:NSPropertyListXMLFormat_v1_0
                                         options:0 error:nil];
                        text = xml ? [[NSString alloc] initWithData:xml
                            encoding:NSUTF8StringEncoding] : nil;
                    }
                }
                if (!text && data)
                    text = [[NSString alloc] initWithData:data
                                                 encoding:NSUTF8StringEncoding];
                if (text.length) {
                    for (NSString *token in tokens) {
                        NSRange r = [text rangeOfString:token
                            options:NSCaseInsensitiveSearch];
                        if (r.location != NSNotFound) {
                            score += 4;
                            NSUInteger start = r.location > 80 ? r.location - 80 : 0;
                            NSUInteger len = MIN(text.length - start, 240);
                            snippet = ZSIPTrim([[text substringWithRange:
                                NSMakeRange(start, len)]
                                stringByReplacingOccurrencesOfString:@"\n"
                                                          withString:@" "]);
                            break;
                        }
                    }
                    if (!snippet.length && score > 0) {
                        snippet = ZSIPTrim([[text substringToIndex:
                            MIN(text.length, 240)]
                            stringByReplacingOccurrencesOfString:@"\n"
                                                      withString:@" "]);
                    }
                }
            }
            [pool addObject:@{@"path": rel, @"full": full,
                              @"size": @(size), @"score": @(score),
                              @"snippet": snippet}];
        }
    }
    [pool sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult byScore = [b[@"score"] compare:a[@"score"]];
        if (byScore != NSOrderedSame) return byScore;
        return [a[@"path"] localizedCaseInsensitiveCompare:b[@"path"]];
    }];
    if (pool.count > 120)
        return [pool subarrayWithRange:NSMakeRange(0, 120)];
    return pool;
}

- (NSString *)promptForQuery:(NSString *)query
                  candidates:(NSArray<NSDictionary *> *)candidates {
    NSMutableString *list = [NSMutableString string];
    for (NSDictionary *c in candidates) {
        [list appendFormat:@"- path: %@ | size: %@",
         c[@"path"], ZSIPFBSize([c[@"size"] unsignedLongLongValue])];
        if ([c[@"snippet"] length])
            [list appendFormat:@" | snippet: %@", c[@"snippet"]];
        [list appendString:@"\n"];
    }
    NSString *attachment = @"";
    if (self.attachedText.length)
        attachment = [NSString stringWithFormat:
            @"\nThe user attached a text file named \"%@\" as context:\n%@\n",
            self.attachedName ?: @"", self.attachedText];
    else if (self.attachedImageJPEG.length)
        attachment = @"\nThe user attached an image/screenshot as context; "
                      "use what it shows to understand the request.\n";
    return [NSString stringWithFormat:
        @"You help search inside an iOS app's extracted files. The user "
         "wrote (Arabic or English): \"%@\"%@"
         "Below are REAL candidate files (relative paths) with short "
         "snippets. Rank only files from this list that best match the "
         "request, at most 10, best first. Never invent a path.\n"
         "Reply with ONLY valid JSON, no markdown:\n"
         "{\"refused\":false,\"results\":[{\"path\":\"<exact path from list>\","
         "\"confidence\":<integer 0-100, how sure this file matches>,"
         "\"reason\":\"<short reason in the user's language>\","
         "\"explain\":\"<one or two sentences in the user's language "
         "explaining why this file matches and what is in it>\","
         "\"match\":\"<exact short text copied from that file's snippet, or empty>\","
         "\"edits\":[]}]}\n"
         "Only if the user explicitly asked to CHANGE something, fill "
         "\"edits\" with up to 5 edits per file (several files may be "
         "edited in one request): "
         "[{\"find\":\"<exact verbatim text from the snippet>\","
         "\"replace\":\"<new text>\",\"summary\":\"<short summary in the "
         "user's language>\"}]. The app applies these edits directly, so "
         "each find must occur exactly once in its file. Otherwise edits "
         "must be an empty array.\n"
         "If nothing matches, return {\"refused\":false,\"results\":[]}.\n"
         "If the request is about FairPlay/decryption, unlocking paid "
         "features, or cheating in games, return "
         "{\"refused\":true,\"results\":[]} and nothing else.\n"
         "Candidates:\n%@",
        query, attachment, list];
}

- (void)runSmartSearch {
    if (self.busy) return;
    NSString *query = ZSIPTrim(self.queryField.text);
    if (!query.length) {
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPLoc(@"اكتب ما الذي تبحث عنه أولاً.",
                                   @"Write what you are looking for first.")];
        return;
    }
    [self.view endEditing:YES];
    if (self.recording) [self stopVoice];
    if (ZSIPSmartQueryIsRefused(query)) {
        self.results = @[];
        [self.tableView reloadData];
        [self setBusy:NO status:nil step:0];
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPSmartRefusalMessage()];
        return;
    }
    if (![self aiConfiguredOrShowMessage]) return;
    [self recordHistory:query];
    NSString *scopePath = self.state.rootPath;
    if (self.scopeControl.selectedSegmentIndex == 1 &&
        self.currentFolderPath.length &&
        ZSIPFBInsideRoot(self.state,
                         self.currentFolderPath.stringByStandardizingPath))
        scopePath = self.currentFolderPath;
    NSInteger filter = self.filterControl.selectedSegmentIndex;
    NSData *image = self.attachedImageJPEG;
    NSUInteger generation = ++self.generation;
    self.results = @[];
    [self.tableView reloadData];
    [self setBusy:YES
           status:ZSIPLoc(@"جارٍ فهرسة ملفات التطبيق…", @"Indexing app files…")
             step:1];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *candidates =
            [weakSelf indexCandidatesForQuery:query generation:generation
                                    scopePath:scopePath filter:filter];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.generation) return;
            if (!candidates.count) {
                [self setBusy:NO
                       status:ZSIPLoc(@"ما لقيت شي مطابق", @"No matching file found")
                         step:0];
                [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                          message:ZSIPLoc(@"ما لقيت شي مطابق", @"No matching file found")];
                return;
            }
            [self setBusy:YES
                   status:ZSIPLoc(@"جارٍ سؤال الذكاء الاصطناعي…", @"Asking the AI…")
                     step:2];
            NSString *prompt = [self promptForQuery:query candidates:candidates];
            NSSet<NSString *> *candidatePaths =
                [NSSet setWithArray:[candidates valueForKey:@"path"]];
            ZSAICompletion completion =
                ^(NSString * _Nullable text, NSString * _Nullable errorText) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || generation != strongSelf.generation) return;
                NSError *error = errorText.length
                    ? [NSError errorWithDomain:@"ZSIPSmartSearch" code:1
                        userInfo:@{NSLocalizedDescriptionKey: errorText}]
                    : nil;
                [strongSelf handleAIResponse:text error:error query:query
                              candidatePaths:candidatePaths];
            };
            if (image.length)
                ZSAISendPromptWithImage(prompt, nil, image, completion);
            else
                ZSAISendPrompt(prompt, nil, completion);
        });
    });
}

// Parses the AI JSON, then VERIFIES every returned path: it must be one
// of the indexed candidates, resolve inside the extracted root, and
// exist on disk. Hallucinated paths are dropped silently. Any edits the
// user asked for are then applied DIRECTLY (no approval dialog), each
// with its own backup and persistent log entry.
- (void)handleAIResponse:(NSString *)response error:(NSError *)error
                   query:(NSString *)query
          candidatePaths:(NSSet<NSString *> *)candidatePaths {
    if (error || !response.length) {
        [self setBusy:NO status:nil step:0];
        NSString *detail = error.localizedDescription ?: @"";
        NSString *lower = detail.lowercaseString;
        BOOL keyProblem = [lower containsString:@"api key"] ||
            [lower containsString:@"api_key"] || [lower containsString:@"401"] ||
            [lower containsString:@"unauthorized"] ||
            [lower containsString:@"مفتاح"];
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:keyProblem
            ? ZSIPLoc(@"الذكاء الاصطناعي غير مضبوط بعد. أضف مفتاح API الخاص بك في إعدادات الذكاء الاصطناعي ثم حاول مرة أخرى.",
                      @"AI is not set up yet. Add your API key in AI Settings, then try again.")
            : [NSString stringWithFormat:
                ZSIPLoc(@"تعذر إكمال البحث الذكي. %@", @"Smart search could not finish. %@"),
                detail]];
        return;
    }
    NSRange open = [response rangeOfString:@"{"];
    NSRange close = [response rangeOfString:@"}" options:NSBackwardsSearch];
    id parsed = nil;
    if (open.location != NSNotFound && close.location != NSNotFound &&
        close.location > open.location) {
        NSData *data = [[response substringWithRange:
            NSMakeRange(open.location, close.location - open.location + 1)]
            dataUsingEncoding:NSUTF8StringEncoding];
        parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }
    if (![parsed isKindOfClass:NSDictionary.class]) {
        [self setBusy:NO status:nil step:0];
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPLoc(@"وصل رد غير مفهوم من الذكاء الاصطناعي. حاول مرة أخرى بصياغة أوضح.",
                                   @"The AI reply could not be understood. Try again with clearer wording.")];
        return;
    }
    if ([parsed[@"refused"] boolValue]) {
        [self setBusy:NO status:nil step:0];
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPSmartRefusalMessage()];
        return;
    }
    NSMutableArray<NSDictionary *> *verified = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (id entry in ([parsed[@"results"] isKindOfClass:NSArray.class]
                      ? parsed[@"results"] : @[])) {
        if (verified.count >= 10) break;
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *rel = [entry[@"path"] isKindOfClass:NSString.class]
            ? ZSIPTrim(entry[@"path"]) : @"";
        if (!rel.length || [seen containsObject:rel]) continue;
        if (![candidatePaths containsObject:rel]) continue;  // hallucinated
        NSString *full = [[self.state.rootPath
            stringByAppendingPathComponent:rel] stringByStandardizingPath];
        if (!ZSIPFBInsideRoot(self.state, full)) continue;
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        [seen addObject:rel];
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        result[@"path"] = rel;
        result[@"full"] = full;
        result[@"reason"] = [entry[@"reason"] isKindOfClass:NSString.class]
            ? entry[@"reason"] : @"";
        result[@"explain"] = [entry[@"explain"] isKindOfClass:NSString.class]
            ? entry[@"explain"] : @"";
        result[@"match"] = [entry[@"match"] isKindOfClass:NSString.class]
            ? entry[@"match"] : @"";
        double confidence = [entry[@"confidence"] isKindOfClass:NSNumber.class]
            ? [entry[@"confidence"] doubleValue] : -1;
        if (confidence > 0 && confidence <= 1) confidence *= 100;
        if (confidence >= 0)
            result[@"confidence"] = @(MIN(100, MAX(0, (NSInteger)confidence)));
        NSMutableArray<NSDictionary *> *edits = [NSMutableArray array];
        NSMutableArray *rawEdits = [NSMutableArray array];
        if ([entry[@"edits"] isKindOfClass:NSArray.class])
            [rawEdits addObjectsFromArray:entry[@"edits"]];
        if ([entry[@"edit"] isKindOfClass:NSDictionary.class])
            [rawEdits addObject:entry[@"edit"]];
        for (id raw in rawEdits) {
            if (edits.count >= 5) break;
            if (![raw isKindOfClass:NSDictionary.class]) continue;
            if ([raw[@"find"] isKindOfClass:NSString.class] &&
                [raw[@"find"] length] &&
                [raw[@"replace"] isKindOfClass:NSString.class]) {
                [edits addObject:@{
                    @"find": raw[@"find"],
                    @"replace": raw[@"replace"],
                    @"summary": [raw[@"summary"] isKindOfClass:NSString.class]
                        ? raw[@"summary"] : @"",
                }];
            }
        }
        if (edits.count) result[@"edits"] = edits;
        [verified addObject:result];
    }
    self.results = verified;
    if (!verified.count) {
        [self setBusy:NO
               status:ZSIPLoc(@"ما لقيت شي مطابق", @"No matching file found")
                 step:0];
        [self.tableView reloadData];
        [self showMessage:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                  message:ZSIPLoc(@"ما لقيت شي مطابق. جرّب وصفاً آخر أو كلمات مختلفة.",
                                   @"No matching file found. Try a different description or other words.")];
        return;
    }
    BOOL wantsEdits = NO;
    for (NSDictionary *result in verified)
        if ([result[@"edits"] count]) wantsEdits = YES;
    if (!wantsEdits) {
        [self setBusy:NO status:[NSString stringWithFormat:
            ZSIPLoc(@"وُجدت %lu نتيجة مطابقة داخل الملفات الفعلية.",
                    @"Found %lu matching result(s) in the actual files."),
            (unsigned long)verified.count] step:4];
        [self.tableView reloadData];
        return;
    }
    // Direct edit, as ordered: no approval dialog. Backup + persistent
    // log + undo cover every applied item.
    [self setBusy:YES
           status:ZSIPLoc(@"جارٍ تنفيذ التعديل…", @"Applying the edit…")
             step:3];
    [self.tableView reloadData];
    NSMutableArray<NSMutableDictionary *> *applied = [NSMutableArray array];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    for (NSDictionary *result in verified)
        for (NSDictionary *edit in result[@"edits"] ?: @[]) {
            NSString *failure = nil;
            NSMutableDictionary *entry =
                [self applyEdit:edit result:result query:query
                        failure:&failure];
            if (entry) [applied addObject:entry];
            else if (failure.length) [failures addObject:failure];
        }
    if (applied.count) {
        [self saveStore];
        if (self.state.onChanged) self.state.onChanged();
    }
    [self setBusy:NO status:applied.count
        ? [NSString stringWithFormat:
            ZSIPLoc(@"قام بالتعديل: %lu تعديلاً. التفاصيل في سجل التعديلات.",
                    @"Edited: %lu change(s). Details are in the edit log."),
            (unsigned long)applied.count]
        : ZSIPLoc(@"لم يُطبَّق أي تعديل.", @"No edit was applied.")
             step:4];
    [self.tableView reloadData];
    [self showEditOutcomeApplied:applied failures:failures];
}

#pragma mark Direct edit: backup, apply, persistent log

- (NSString *)backupDirectory {
    // Outside the extracted tree so backups never get packaged.
    NSString *base = self.state.trashPath.length
        ? self.state.trashPath.stringByDeletingLastPathComponent
        : self.state.rootPath.stringByDeletingLastPathComponent;
    NSString *dir = [base stringByAppendingPathComponent:@".smart-backups"];
    if (ZSIPFBInsideRoot(self.state, dir.stringByStandardizingPath)) return nil;
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil error:nil];
    return dir;
}

// Applies one edit item. Returns the persistent log entry on success, or
// nil with an honest failure line. Never edits without a backup.
- (NSMutableDictionary *)applyEdit:(NSDictionary *)edit
                            result:(NSDictionary *)result
                             query:(NSString *)query
                           failure:(NSString **)failure {
    NSString *full = result[@"full"];
    NSString *rel = result[@"path"];
    if (!ZSIPFBInsideRoot(self.state, full.stringByStandardizingPath) ||
        ![NSFileManager.defaultManager fileExistsAtPath:full]) {
        *failure = [NSString stringWithFormat:
            ZSIPLoc(@"%@: الملف لم يعد موجوداً داخل التطبيق.",
                    @"%@: the file no longer exists inside the app."), rel];
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:full];
    NSString *text = data ? [[NSString alloc] initWithData:data
        encoding:NSUTF8StringEncoding] : nil;
    if (!text) {
        *failure = [NSString stringWithFormat:
            ZSIPLoc(@"%@: ليس نصاً قابلاً للتعديل بهذه الطريقة.",
                    @"%@: not editable text in this way."), rel];
        return nil;
    }
    NSString *find = edit[@"find"];
    NSRange first = [text rangeOfString:find];
    NSUInteger occurrences = 0;
    NSRange scan = NSMakeRange(0, text.length);
    while (YES) {
        NSRange r = [text rangeOfString:find options:0 range:scan];
        if (r.location == NSNotFound) break;
        occurrences++;
        NSUInteger next = r.location + MAX(r.length, 1);
        if (next >= text.length) break;
        scan = NSMakeRange(next, text.length - next);
    }
    if (first.location == NSNotFound || occurrences != 1) {
        *failure = [NSString stringWithFormat:
            ZSIPLoc(@"%@: النص المطلوب استبداله غير موجود مرة واحدة بالضبط، فلم يُعدَّل حفاظاً على سلامة الملف.",
                    @"%@: the text to replace does not occur exactly once, so it was not edited, to keep the file safe."),
            rel];
        return nil;
    }
    NSString *backupDir = [self backupDirectory];
    if (!backupDir) {
        *failure = [NSString stringWithFormat:
            ZSIPLoc(@"%@: تعذر تجهيز النسخة الاحتياطية، فلم يُعدَّل.",
                    @"%@: the backup could not be prepared, so it was not edited."),
            rel];
        return nil;
    }
    NSString *unique = [[NSUUID UUID].UUIDString substringToIndex:8];
    NSString *backup = [backupDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%lld-%@-%@",
            (long long)[NSDate.date timeIntervalSince1970], unique,
            full.lastPathComponent]];
    NSError *error = nil;
    if (![NSFileManager.defaultManager copyItemAtPath:full toPath:backup
                                                error:&error]) {
        *failure = [NSString stringWithFormat:@"%@: %@", rel,
                    error.localizedDescription ?: @""];
        return nil;
    }
    NSString *updated = [text stringByReplacingCharactersInRange:first
                                                      withString:edit[@"replace"]];
    if (!ZSIPFBWritePreserving(full,
            [updated dataUsingEncoding:NSUTF8StringEncoding], &error)) {
        *failure = [NSString stringWithFormat:@"%@: %@", rel,
                    error.localizedDescription ?: @""];
        return nil;
    }
    NSMutableDictionary *entry = [@{
        @"id": [NSUUID UUID].UUIDString,
        @"date": @([NSDate.date timeIntervalSince1970]),
        @"query": query ?: @"",
        @"path": rel ?: @"",
        @"full": full ?: @"",
        @"root": self.state.rootPath.stringByStandardizingPath ?: @"",
        @"before": find ?: @"",
        @"after": edit[@"replace"] ?: @"",
        @"summary": edit[@"summary"] ?: @"",
        @"backup": backup,
        @"undone": @NO,
    } mutableCopy];
    [self.editLog insertObject:entry atIndex:0];
    return entry;
}

- (void)showEditOutcomeApplied:(NSArray<NSMutableDictionary *> *)applied
                      failures:(NSArray<NSString *> *)failures {
    NSMutableString *message = [NSMutableString string];
    if (applied.count) {
        [message appendString:ZSIPLoc(
            @"قام بالتعديل. الأشياء المعدّلة بالضبط:",
            @"Edited. Exactly what changed:")];
        for (NSDictionary *entry in applied) {
            [message appendFormat:@"\n\n• %@\n%@: %@\n%@: %@",
                entry[@"path"],
                ZSIPLoc(@"قبل", @"Before"),
                ZSIPSmartTruncate(entry[@"before"], 160),
                ZSIPLoc(@"بعد", @"After"),
                ZSIPSmartTruncate(entry[@"after"], 160)];
            if ([entry[@"summary"] length])
                [message appendFormat:@"\n%@", entry[@"summary"]];
        }
        [message appendString:ZSIPLoc(
            @"\n\nحُفظت نسخة احتياطية قبل كل تعديل، والسجل محفوظ في «سجل التعديلات» حتى بعد إعادة فتح التطبيق.",
            @"\n\nA backup was kept before every edit, and the log is saved in Edit Log even after reopening the app.")];
    }
    if (failures.count) {
        if (message.length) [message appendString:@"\n\n"];
        [message appendString:ZSIPLoc(@"لم يُعدَّل:", @"Not edited:")];
        for (NSString *failure in failures)
            [message appendFormat:@"\n• %@", failure];
    }
    if (!message.length) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:applied.count
            ? ZSIPLoc(@"قام بالتعديل", @"Edited")
            : ZSIPLoc(@"بحث ذكي", @"Smart Search")
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    if (applied.count) {
        [alert addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"تراجع الكل", @"Undo All")
                      style:UIAlertActionStyleDestructive
                    handler:^(UIAlertAction *action) {
            [weakSelf undoEntries:applied];
        }]];
        [alert addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
            [weakSelf showEditLog];
        }]];
    }
    [alert addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"حسناً", @"OK")
                  style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Undo (per entry / last / all)

- (BOOL)undoEntry:(NSMutableDictionary *)entry {
    if ([entry[@"undone"] boolValue]) return NO;
    NSString *full = entry[@"full"];
    NSString *root = entry[@"root"];
    NSString *backup = entry[@"backup"];
    if (!full.length || !root.length || !backup.length) return NO;
    NSString *stdFull = full.stringByStandardizingPath;
    NSString *stdRoot = root.stringByStandardizingPath;
    if (![stdFull hasPrefix:[stdRoot stringByAppendingString:@"/"]])
        return NO;
    NSData *backupData = [NSData dataWithContentsOfFile:backup];
    if (!backupData) return NO;
    NSError *error = nil;
    if (!ZSIPFBWritePreserving(full, backupData, &error)) return NO;
    entry[@"undone"] = @YES;
    entry[@"undoneDate"] = @([NSDate.date timeIntervalSince1970]);
    return YES;
}

- (void)undoEntries:(NSArray<NSMutableDictionary *> *)entries {
    NSUInteger undone = 0, failed = 0;
    BOOL touchesCurrent = NO;
    for (NSMutableDictionary *entry in entries) {
        if ([entry[@"undone"] boolValue]) continue;
        if ([self undoEntry:entry]) {
            undone++;
            if ([entry[@"root"] isEqualToString:
                    self.state.rootPath.stringByStandardizingPath])
                touchesCurrent = YES;
        } else failed++;
    }
    [self saveStore];
    if (touchesCurrent && self.state.onChanged) self.state.onChanged();
    [self.tableView reloadData];
    if (!undone && !failed) {
        [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                  message:ZSIPLoc(@"لا يوجد تعديل يمكن التراجع عنه.",
                                   @"There is no edit to undo.")];
        return;
    }
    NSMutableString *message = [NSMutableString stringWithFormat:
        ZSIPLoc(@"تم التراجع عن %lu تعديلاً واستُعيدت الملفات كما كانت قبلها.",
                @"Undid %lu edit(s); files are back to how they were before them."),
        (unsigned long)undone];
    if (failed)
        [message appendFormat:ZSIPLoc(
            @"\nتعذر التراجع عن %lu (النسخة الاحتياطية أو الملف غير موجود).",
            @"\nCould not undo %lu (backup or file missing)."),
            (unsigned long)failed];
    [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log") message:message];
}

- (void)undoLastFromLog {
    [self loadStore];
    for (NSMutableDictionary *entry in self.editLog)
        if (![entry[@"undone"] boolValue]) {
            [self undoEntries:@[entry]];
            return;
        }
    [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
              message:ZSIPLoc(@"لا يوجد تعديل يمكن التراجع عنه.",
                               @"There is no edit to undo.")];
}

- (void)undoAllEdits {
    [self loadStore];
    NSMutableArray *pending = [NSMutableArray array];
    for (NSMutableDictionary *entry in self.editLog)
        if (![entry[@"undone"] boolValue]) [pending addObject:entry];
    if (!pending.count) {
        [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                  message:ZSIPLoc(@"لا يوجد تعديل يمكن التراجع عنه.",
                                   @"There is no edit to undo.")];
        return;
    }
    [self undoEntries:pending];
}

- (void)exportReport {
    [self loadStore];
    if (!self.editLog.count) {
        [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                  message:ZSIPLoc(@"لا توجد تعديلات بعد لتصدير تقرير بها.",
                                   @"There are no edits yet to export a report for.")];
        return;
    }
    NSMutableString *report = [NSMutableString stringWithFormat:@"%@\n%@\n",
        ZSIPLoc(@"تقرير تعديلات البحث الذكي — Demo Studio",
                @"Smart Search Edit Report — Demo Studio"),
        ZSIPSmartDateText(@([NSDate.date timeIntervalSince1970]))];
    for (NSDictionary *entry in self.editLog) {
        [report appendFormat:
            @"\n----------------------------------------\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@:\n%@\n%@:\n%@\n%@: %@\n",
            ZSIPLoc(@"الوقت", @"Time"), ZSIPSmartDateText(entry[@"date"]),
            ZSIPLoc(@"الطلب", @"Request"), entry[@"query"] ?: @"",
            ZSIPLoc(@"الملف", @"File"), entry[@"path"] ?: @"",
            ZSIPLoc(@"الملخص", @"Summary"), entry[@"summary"] ?: @"",
            ZSIPLoc(@"قبل", @"Before"), entry[@"before"] ?: @"",
            ZSIPLoc(@"بعد", @"After"), entry[@"after"] ?: @"",
            ZSIPLoc(@"الحالة", @"Status"),
            [entry[@"undone"] boolValue]
                ? ZSIPLoc(@"تم التراجع عنه", @"Undone")
                : ZSIPLoc(@"مطبّق", @"Applied")];
    }
    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"DemoStudio-Edit-Report.txt"];
    NSError *error = nil;
    if (![report writeToFile:path atomically:YES
                    encoding:NSUTF8StringEncoding error:&error]) {
        [self showMessage:ZSIPLoc(@"سجل التعديلات", @"Edit Log")
                  message:error.localizedDescription ?: @""];
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]]
        applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect =
        CGRectMake(self.view.bounds.size.width / 2, 80, 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

#pragma mark Table sections

- (NSArray<NSNumber *> *)smartSections {
    if (self.logMode) return @[@(ZSIPSmartSectionLog)];
    NSMutableArray<NSNumber *> *sections = [NSMutableArray array];
    if (self.results.count) [sections addObject:@(ZSIPSmartSectionResults)];
    if (self.favorites.count) [sections addObject:@(ZSIPSmartSectionFavorites)];
    if (self.history.count) [sections addObject:@(ZSIPSmartSectionHistory)];
    if (self.editLog.count) [sections addObject:@(ZSIPSmartSectionLatestEdits)];
    if (!sections.count) [sections addObject:@(ZSIPSmartSectionEmpty)];
    return sections;
}

- (ZSIPSmartSection)sectionKind:(NSInteger)section {
    NSArray<NSNumber *> *sections = [self smartSections];
    return section < (NSInteger)sections.count
        ? (ZSIPSmartSection)sections[section].integerValue
        : ZSIPSmartSectionEmpty;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self smartSections].count;
}

- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section {
    switch ([self sectionKind:section]) {
        case ZSIPSmartSectionResults: return self.results.count;
        case ZSIPSmartSectionFavorites: return self.favorites.count;
        case ZSIPSmartSectionHistory: return MIN(self.history.count, 10);
        case ZSIPSmartSectionLatestEdits: return MIN(self.editLog.count, 5);
        case ZSIPSmartSectionLog: return self.editLog.count;
        case ZSIPSmartSectionEmpty: return 1;
    }
    return 0;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    switch ([self sectionKind:section]) {
        case ZSIPSmartSectionResults:
            return ZSIPLoc(@"النتائج — اضغط أي نتيجة لفتح الملف أو شرحها",
                           @"Results — tap one to open or explain it");
        case ZSIPSmartSectionFavorites:
            return ZSIPLoc(@"المفضلة", @"Favorites");
        case ZSIPSmartSectionHistory:
            return ZSIPLoc(@"تاريخ البحث", @"Search History");
        case ZSIPSmartSectionLatestEdits:
            return ZSIPLoc(@"آخر التعديلات — السجل الكامل في «سجل التعديلات»",
                           @"Latest Edits — full log in Edit Log");
        case ZSIPSmartSectionLog:
            return self.editLog.count
                ? ZSIPLoc(@"كل التعديلات المحفوظة", @"All Saved Edits")
                : ZSIPLoc(@"لا توجد تعديلات بعد", @"No edits yet");
        case ZSIPSmartSectionEmpty:
            return nil;
    }
    return nil;
}

- (UITableViewCell *)baseCell:(NSString *)title detail:(NSString *)detail
                         icon:(NSString *)icon {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 6;
    if (icon.length) {
        cell.imageView.image = [UIImage systemImageNamed:icon];
        [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:icon]];
    }
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (UITableViewCell *)editEntryCell:(NSDictionary *)entry {
    NSString *title = [(NSString *)entry[@"path"] lastPathComponent];
    if ([entry[@"undone"] boolValue])
        title = [title stringByAppendingFormat:@" — %@",
                 ZSIPLoc(@"تم التراجع", @"Undone")];
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@\n%@",
        ZSIPSmartDateText(entry[@"date"]), entry[@"path"] ?: @""];
    if ([entry[@"summary"] length])
        [detail appendFormat:@"\n%@", entry[@"summary"]];
    [detail appendFormat:@"\n%@: %@\n%@: %@",
        ZSIPLoc(@"قبل", @"Before"), ZSIPSmartTruncate(entry[@"before"], 120),
        ZSIPLoc(@"بعد", @"After"), ZSIPSmartTruncate(entry[@"after"], 120)];
    return [self baseCell:title detail:detail icon:@"pencil.circle.fill"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch ([self sectionKind:indexPath.section]) {
        case ZSIPSmartSectionResults: {
            NSDictionary *result = self.results[indexPath.row];
            NSMutableString *detail =
                [NSMutableString stringWithString:result[@"path"]];
            if (result[@"confidence"])
                [detail appendFormat:@"\n%@: %@%%",
                    ZSIPLoc(@"الثقة", @"Confidence"), result[@"confidence"]];
            if ([result[@"reason"] length])
                [detail appendFormat:@"\n%@", result[@"reason"]];
            if ([result[@"edits"] count])
                [detail appendFormat:@"\n%@",
                    ZSIPLoc(@"قام بالتعديل — اضغط لعرض الفرق قبل/بعد",
                            @"Edited — tap to see the before/after diff")];
            UITableViewCell *cell = [self baseCell:
                [(NSString *)result[@"path"] lastPathComponent]
                detail:detail icon:ZSIPFBIcon(result[@"full"], NO)];
            return cell;
        }
        case ZSIPSmartSectionFavorites:
            return [self baseCell:self.favorites[indexPath.row]
                           detail:ZSIPLoc(@"اضغط للبحث بها مرة أخرى",
                                           @"Tap to search with it again")
                             icon:@"star.fill"];
        case ZSIPSmartSectionHistory: {
            NSDictionary *item = self.history[indexPath.row];
            return [self baseCell:item[@"query"]
                           detail:ZSIPSmartDateText(item[@"date"])
                             icon:@"clock"];
        }
        case ZSIPSmartSectionLatestEdits:
        case ZSIPSmartSectionLog:
            return [self editEntryCell:self.editLog[indexPath.row]];
        case ZSIPSmartSectionEmpty: {
            UITableViewCell *cell = [self baseCell:
                ZSIPLoc(@"ابحث بالعربية داخل ملفات التطبيق",
                        @"Search this app's files in Arabic or English")
                detail:ZSIPLoc(@"جرّب مثالاً جاهزاً بالأعلى، أو اكتب طلبك، أو تحدث بالميكروفون. تاريخ البحث والمفضلة وسجل التعديلات ستظهر هنا وتبقى محفوظة.",
                                @"Try a ready example above, type your request, or speak with the microphone. History, favorites and the edit log will appear here and stay saved.")
                  icon:@"sparkles"];
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
    }
    return [self baseCell:@"" detail:nil icon:nil];
}

- (BOOL)tableView:(UITableView *)tableView
    canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    ZSIPSmartSection kind = [self sectionKind:indexPath.section];
    return kind == ZSIPSmartSectionHistory ||
           kind == ZSIPSmartSectionFavorites;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    ZSIPSmartSection kind = [self sectionKind:indexPath.section];
    if (kind == ZSIPSmartSectionHistory &&
        indexPath.row < (NSInteger)self.history.count)
        [self.history removeObjectAtIndex:indexPath.row];
    else if (kind == ZSIPSmartSectionFavorites &&
             indexPath.row < (NSInteger)self.favorites.count)
        [self.favorites removeObjectAtIndex:indexPath.row];
    else return;
    [self saveStore];
    [tableView reloadData];
}

- (void)explainResult:(NSDictionary *)result {
    NSMutableString *message = [NSMutableString stringWithString:result[@"path"]];
    if (result[@"confidence"])
        [message appendFormat:@"\n%@: %@%%",
            ZSIPLoc(@"الثقة", @"Confidence"), result[@"confidence"]];
    if ([result[@"reason"] length])
        [message appendFormat:@"\n\n%@", result[@"reason"]];
    if ([result[@"explain"] length])
        [message appendFormat:@"\n\n%@", result[@"explain"]];
    if (![result[@"reason"] length] && ![result[@"explain"] length])
        [message appendFormat:@"\n\n%@", ZSIPLoc(
            @"لم يقدم الذكاء الاصطناعي شرحاً إضافياً لهذه النتيجة.",
            @"The AI gave no extra explanation for this result.")];
    if ([result[@"match"] length])
        [message appendFormat:@"\n\n%@:\n%@",
            ZSIPLoc(@"النص المطابق داخل الملف", @"Matching text in the file"),
            ZSIPSmartTruncate(result[@"match"], 300)];
    [self showMessage:[(NSString *)result[@"path"] lastPathComponent]
              message:message];
}

- (void)showDiffForResult:(NSDictionary *)result {
    NSMutableString *message = [NSMutableString stringWithString:result[@"path"]];
    BOOL any = NO;
    for (NSDictionary *entry in self.editLog) {
        if (![entry[@"path"] isEqualToString:result[@"path"]]) continue;
        any = YES;
        [message appendFormat:@"\n\n%@\n%@: %@\n%@: %@",
            ZSIPSmartDateText(entry[@"date"]),
            ZSIPLoc(@"قبل", @"Before"),
            ZSIPSmartTruncate(entry[@"before"], 300),
            ZSIPLoc(@"بعد", @"After"),
            ZSIPSmartTruncate(entry[@"after"], 300)];
        if ([entry[@"undone"] boolValue])
            [message appendFormat:@"\n%@", ZSIPLoc(@"تم التراجع عنه", @"Undone")];
    }
    if (!any)
        [message appendFormat:@"\n\n%@", ZSIPLoc(
            @"لا يوجد تعديل محفوظ لهذا الملف في السجل.",
            @"No saved edit for this file in the log.")];
    [self showMessage:ZSIPLoc(@"الفرق قبل / بعد", @"Before / After Diff")
              message:message];
}

- (void)resultActions:(NSDictionary *)result sourceView:(UIView *)sourceView {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[(NSString *)result[@"path"] lastPathComponent]
                         message:result[@"path"]
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"فتح الملف", @"Open File")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        if (weakSelf.onOpen) weakSelf.onOpen(result[@"full"],
            [result[@"match"] length] ? result[@"match"] : nil);
    }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"شرح النتيجة", @"Explain Result")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        [weakSelf explainResult:result];
    }]];
    if ([result[@"edits"] count])
        [sheet addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"عرض الفرق قبل / بعد", @"Show Before / After Diff")
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
            [weakSelf showDiffForResult:result];
        }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"نسخ المسار", @"Copy Path")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = result[@"path"];
        weakSelf.statusLabel.text = ZSIPLoc(@"نُسخ المسار.", @"Path copied.");
    }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                  style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sourceView ?: self.view;
    sheet.popoverPresentationController.sourceRect =
        sourceView ? sourceView.bounds
                   : CGRectMake(self.view.bounds.size.width / 2, 80, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)editEntryActions:(NSMutableDictionary *)entry
              sourceView:(UIView *)sourceView {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[(NSString *)entry[@"path"] lastPathComponent]
                         message:[NSString stringWithFormat:@"%@\n%@",
                             ZSIPSmartDateText(entry[@"date"]), entry[@"path"]]
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"عرض الفرق قبل / بعد", @"Show Before / After Diff")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        [weakSelf showMessage:ZSIPLoc(@"الفرق قبل / بعد", @"Before / After Diff")
                      message:[NSString stringWithFormat:
            @"%@\n\n%@: %@\n\n%@:\n%@\n\n%@:\n%@",
            entry[@"path"],
            ZSIPLoc(@"الطلب", @"Request"), entry[@"query"] ?: @"",
            ZSIPLoc(@"قبل", @"Before"), entry[@"before"] ?: @"",
            ZSIPLoc(@"بعد", @"After"), entry[@"after"] ?: @""]];
    }]];
    if (![entry[@"undone"] boolValue])
        [sheet addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"تراجع هذا التعديل", @"Undo This Edit")
                      style:UIAlertActionStyleDestructive
                    handler:^(UIAlertAction *action) {
            [weakSelf undoEntries:@[entry]];
        }]];
    if (self.onOpen && [entry[@"full"] length] &&
        ZSIPFBInsideRoot(self.state,
                         [(NSString *)entry[@"full"] stringByStandardizingPath]))
        [sheet addAction:[UIAlertAction
            actionWithTitle:ZSIPLoc(@"فتح الملف", @"Open File")
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
            if (weakSelf.onOpen) weakSelf.onOpen(entry[@"full"],
                [entry[@"after"] length] ? entry[@"after"] : nil);
        }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"نسخ المسار", @"Copy Path")
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = entry[@"path"];
    }]];
    [sheet addAction:[UIAlertAction
        actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                  style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sourceView ?: self.view;
    sheet.popoverPresentationController.sourceRect =
        sourceView ? sourceView.bounds
                   : CGRectMake(self.view.bounds.size.width / 2, 80, 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UIView *cell = [tableView cellForRowAtIndexPath:indexPath];
    switch ([self sectionKind:indexPath.section]) {
        case ZSIPSmartSectionResults:
            [self resultActions:self.results[indexPath.row] sourceView:cell];
            break;
        case ZSIPSmartSectionFavorites:
            self.queryField.text = self.favorites[indexPath.row];
            [self runSmartSearch];
            break;
        case ZSIPSmartSectionHistory:
            self.queryField.text = self.history[indexPath.row][@"query"];
            [self runSmartSearch];
            break;
        case ZSIPSmartSectionLatestEdits:
        case ZSIPSmartSectionLog:
            [self editEntryActions:self.editLog[indexPath.row]
                        sourceView:cell];
            break;
        case ZSIPSmartSectionEmpty:
            break;
    }
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if ([self sectionKind:indexPath.section] != ZSIPSmartSectionResults)
        return nil;
    NSDictionary *result = self.results[indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration
        configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        UIAction *open = [UIAction
            actionWithTitle:ZSIPLoc(@"فتح الملف", @"Open File")
                      image:[UIImage systemImageNamed:@"doc.text"]
                 identifier:nil
                    handler:^(__unused UIAction *action) {
            if (weakSelf.onOpen) weakSelf.onOpen(result[@"full"],
                [result[@"match"] length] ? result[@"match"] : nil);
        }];
        UIAction *explain = [UIAction
            actionWithTitle:ZSIPLoc(@"شرح النتيجة", @"Explain Result")
                      image:[UIImage systemImageNamed:@"text.bubble"]
                 identifier:nil
                    handler:^(__unused UIAction *action) {
            [weakSelf explainResult:result];
        }];
        UIAction *copy = [UIAction
            actionWithTitle:ZSIPLoc(@"نسخ المسار", @"Copy Path")
                      image:[UIImage systemImageNamed:@"doc.on.doc"]
                 identifier:nil
                    handler:^(__unused UIAction *action) {
            UIPasteboard.generalPasteboard.string = result[@"path"];
        }];
        return [UIMenu menuWithTitle:result[@"path"]
                            children:@[open, explain, copy]];
    }];
}

@end


@interface ZSIPFileBrowserVC : UITableViewController
    <UIDocumentPickerDelegate, UISearchResultsUpdating, UISearchBarDelegate>
- (instancetype)initWithState:(ZSIPFBState *)state path:(NSString *)path;
@property (nonatomic, strong) ZSIPFBState *state;
@property (nonatomic, copy) NSString *currentPath;
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, strong) NSArray<NSDictionary *> *searchResults;
@property (nonatomic, assign) BOOL searching;
@property (nonatomic, strong) UISearchController *search;
@property (nonatomic, assign) BOOL selectionMode;
@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@property (nonatomic, assign) NSUInteger searchGeneration;
@property (nonatomic, copy) NSString *pendingReplacePath;
@property (nonatomic, assign) BOOL importing;
@end

@implementation ZSIPFileBrowserVC

- (instancetype)initWithState:(ZSIPFBState *)state path:(NSString *)path {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _state = state;
        _currentPath = [path copy];
        _selected = [NSMutableSet set];
        _items = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    NSString *rel = ZSIPFBRel(self.state, self.currentPath);
    self.title = rel.length ? self.currentPath.lastPathComponent
                            : ZSIPLoc(@"ملفات IPA", @"IPA Files");
    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.search.searchBar.placeholder = ZSIPLoc(@"بحث بالاسم أو داخل الملفات", @"Search by name or inside files");
    self.search.searchBar.scopeButtonTitles = @[
        ZSIPLoc(@"المجلد", @"Folder"),
        ZSIPLoc(@"الكل", @"All"),
        ZSIPLoc(@"نص هنا", @"Text Here"),
        ZSIPLoc(@"نص الكل", @"Text All"),
    ];
    self.search.searchBar.showsScopeBar = YES;
    self.search.searchBar.delegate = self;
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    [self rebuildBar];
    [self reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.searching) [self reload];
}

- (void)rebuildBar {
    UIBarButtonItem *add = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"plus.circle"]
                style:UIBarButtonItemStylePlain target:self action:@selector(showAddMenu:)];
    UIBarButtonItem *more = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                style:UIBarButtonItemStylePlain target:self action:@selector(showMoreMenu:)];
    UIBarButtonItem *smart = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"sparkles"]
                style:UIBarButtonItemStylePlain target:self action:@selector(showSmartSearch)];
    smart.accessibilityLabel = ZSIPLoc(@"بحث ذكي", @"Smart Search");
    self.navigationItem.rightBarButtonItems = @[smart, add, more];
    if (self.selectionMode) {
        UIBarButtonItem *exportItem = [[UIBarButtonItem alloc]
            initWithTitle:[NSString stringWithFormat:ZSIPLoc(@"تصدير (%lu)", @"Export (%lu)"),
                           (unsigned long)self.selected.count]
                    style:UIBarButtonItemStylePlain target:self action:@selector(exportSelected:)];
        exportItem.enabled = self.selected.count > 0;
        UIBarButtonItem *space = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
        UIBarButtonItem *del = [[UIBarButtonItem alloc]
            initWithTitle:[NSString stringWithFormat:ZSIPLoc(@"حذف (%lu)", @"Delete (%lu)"),
                           (unsigned long)self.selected.count]
                    style:UIBarButtonItemStylePlain target:self action:@selector(deleteSelected)];
        del.enabled = self.selected.count > 0;
        del.tintColor = UIColor.systemRedColor;
        UIBarButtonItem *done = [[UIBarButtonItem alloc]
            initWithTitle:ZSIPLoc(@"تم", @"Done") style:UIBarButtonItemStyleDone
                   target:self action:@selector(toggleSelectionMode)];
        self.toolbarItems = @[exportItem, space, del, space, done];
        [self.navigationController setToolbarHidden:NO animated:YES];
    } else {
        self.toolbarItems = @[];
        [self.navigationController setToolbarHidden:YES animated:YES];
    }
}

- (NSDictionary *)itemForPath:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    struct stat st;
    BOOL isLink = lstat(path.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode);
    BOOL isDir = NO;
    [fm fileExistsAtPath:path isDirectory:&isDir];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    return @{@"name": path.lastPathComponent ?: @"",
             @"path": path,
             @"dir": @(isDir && !isLink),
             @"link": @(isLink),
             @"size": attrs[NSFileSize] ?: @0,
             @"date": attrs.fileModificationDate ?: [NSDate distantPast],
             @"rel": ZSIPFBRel(self.state, path)};
}

- (void)reload {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:self.currentPath error:nil])
        [items addObject:[self itemForPath:[self.currentPath stringByAppendingPathComponent:name]]];
    NSInteger mode = self.state.sortMode;
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL da = [a[@"dir"] boolValue], db = [b[@"dir"] boolValue];
        if (da != db) return da ? NSOrderedAscending : NSOrderedDescending;
        switch (mode) {
            case 1: return [b[@"size"] compare:a[@"size"]];
            case 2: return [b[@"date"] compare:a[@"date"]];
            case 3: {
                NSComparisonResult c = [[(NSString *)a[@"name"] pathExtension].lowercaseString
                    compare:[(NSString *)b[@"name"] pathExtension].lowercaseString];
                return c != NSOrderedSame ? c
                    : [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
            }
            default:
                return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }
    }];
    self.items = items;
    [self.tableView reloadData];
}

- (NSArray<NSDictionary *> *)visibleItems {
    return self.searching ? (self.searchResults ?: @[]) : self.items;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self visibleItems].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSString *rel = ZSIPFBRel(self.state, self.currentPath);
    NSString *where = rel.length ? rel : ZSIPLoc(@"جذر IPA", @"IPA root");
    if (self.searching)
        return [NSString stringWithFormat:ZSIPLoc(@"نتائج البحث: %lu", @"Search results: %lu"),
                (unsigned long)[self visibleItems].count];
    return [NSString stringWithFormat:@"%@ · %lu %@",
            where, (unsigned long)self.items.count,
            ZSIPLoc(@"عنصر", @"items")];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = [self visibleItems][indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    cell.textLabel.text = item[@"name"];
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    BOOL isDir = [item[@"dir"] boolValue];
    NSString *icon = [item[@"link"] boolValue] ? @"link" : ZSIPFBIcon(item[@"path"], isDir);
    cell.imageView.image = [UIImage systemImageNamed:icon];
    [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:icon]];
    if (self.searching && [item[@"snippet"] length]) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@\n%@",
                                     item[@"rel"], item[@"snippet"]];
    } else if (self.searching) {
        cell.detailTextLabel.text = item[@"rel"];
    } else if (isDir) {
        NSUInteger count = [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:item[@"path"] error:nil].count;
        cell.detailTextLabel.text = [NSString stringWithFormat:ZSIPLoc(@"مجلد · %lu عنصر", @"Folder · %lu items"),
                                     (unsigned long)count];
    } else if ([item[@"link"] boolValue]) {
        NSString *target = [NSFileManager.defaultManager
            destinationOfSymbolicLinkAtPath:item[@"path"] error:nil];
        cell.detailTextLabel.text = [NSString stringWithFormat:ZSIPLoc(@"رابط رمزي ← %@", @"Symbolic link → %@"),
                                     target ?: @"?"];
    } else {
        NSDateFormatter *fmt = [NSDateFormatter new];
        fmt.dateStyle = NSDateFormatterShortStyle;
        fmt.timeStyle = NSDateFormatterNoStyle;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
            ZSIPFBSize([item[@"size"] unsignedLongLongValue]),
            [fmt stringFromDate:item[@"date"]]];
    }
    if (self.selectionMode && !self.searching) {
        cell.accessoryType = [self.selected containsObject:item[@"path"]]
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)openItem:(NSDictionary *)item searchTerm:(NSString *)term {
    NSString *path = item[@"path"];
    if ([item[@"link"] boolValue]) {
        NSString *target = [NSFileManager.defaultManager
            destinationOfSymbolicLinkAtPath:path error:nil];
        NSString *resolved = target.isAbsolutePath ? target
            : [[path.stringByDeletingLastPathComponent
                stringByAppendingPathComponent:target] stringByStandardizingPath];
        if (!ZSIPFBInsideRoot(self.state, resolved) ||
            ![NSFileManager.defaultManager fileExistsAtPath:resolved]) {
            ZSIPFBAlert(self, ZSIPLoc(@"رابط رمزي", @"Symbolic Link"),
                [NSString stringWithFormat:ZSIPLoc(@"يشير إلى: %@\nالهدف خارج IPA أو غير موجود، فلا يُفتح. يمكنك حذف الرابط أو تصديره من القائمة.",
                                                   @"Points to: %@\nThe target is outside the IPA or missing, so it is not opened. You can delete or export the link from the menu."),
                 target ?: @"?"]);
            return;
        }
        path = resolved;
        item = [self itemForPath:path];
    }
    if ([item[@"dir"] boolValue]) {
        ZSIPFileBrowserVC *vc = [[ZSIPFileBrowserVC alloc] initWithState:self.state path:path];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    unsigned long long size = [item[@"size"] unsignedLongLongValue];
    BOOL textLike = ZSIPFBIsTextPath(path) ||
        ZSIPFBExtIn(path, @[@"plist", @"strings", @"stringsdict"]);
    // A text extension with binary content still opens: editor falls back
    // to Latin-1, and Hex is available from the menu for exact bytes.
    if (textLike && !ZSIPFBIsImagePath(path)) {
        ZSIPTextEditorVC *vc = [ZSIPTextEditorVC new];
        vc.path = path;
        vc.state = self.state;
        vc.initialSearch = term;
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    (void)size;
    ZSIPPreviewVC *vc = [ZSIPPreviewVC new];
    vc.path = path;
    vc.state = self.state;
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *item = [self visibleItems][indexPath.row];
    if (self.selectionMode && !self.searching) {
        if ([self.selected containsObject:item[@"path"]])
            [self.selected removeObject:item[@"path"]];
        else
            [self.selected addObject:item[@"path"]];
        [self rebuildBar];
        [tableView reloadRowsAtIndexPaths:@[indexPath]
                         withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    NSString *term = nil;
    if (self.searching && self.search.searchBar.selectedScopeButtonIndex >= 2)
        term = ZSIPTrim(self.search.searchBar.text);
    [self openItem:item searchTerm:term];
}

#pragma mark Search

- (void)searchBar:(UISearchBar *)searchBar
    selectedScopeButtonIndexDidChange:(NSInteger)selectedScope {
    [self updateSearchResultsForSearchController:self.search];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = ZSIPTrim(searchController.searchBar.text);
    NSInteger scope = searchController.searchBar.selectedScopeButtonIndex;
    self.searchGeneration++;
    NSUInteger generation = self.searchGeneration;
    if (!query.length) {
        self.searching = NO;
        self.searchResults = nil;
        [self.tableView reloadData];
        return;
    }
    self.searching = YES;
    if (scope == 0) {
        // Current folder only, by name.
        NSMutableArray *found = [NSMutableArray array];
        for (NSDictionary *item in self.items)
            if ([item[@"name"] rangeOfString:query
                                     options:NSCaseInsensitiveSearch].location != NSNotFound)
                [found addObject:item];
        self.searchResults = found;
        [self.tableView reloadData];
        return;
    }
    // Recursive modes run off the main thread; a newer keystroke cancels
    // the previous scan by generation.
    NSString *base = (scope == 1 || scope == 3) ? self.state.rootPath : self.currentPath;
    BOOL content = scope >= 2;
    ZSIPFBState *state = self.state;
    self.searchResults = @[];
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *found = [NSMutableArray array];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:base];
        NSString *rel;
        NSUInteger scannedFiles = 0;
        const unsigned long long contentCap = 2ULL * 1024 * 1024;
        while ((rel = [e nextObject])) {
            if (generation != self.searchGeneration) return;
            @autoreleasepool {
                NSString *full = [base stringByAppendingPathComponent:rel];
                if (!content) {
                    if ([rel.lastPathComponent rangeOfString:query
                                                     options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        [found addObject:[self itemForPath:full]];
                        if (found.count >= 500) break;
                    }
                    continue;
                }
                // Content search: text-like files only, capped size/count.
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
                if (!ZSIPFBIsTextPath(full) &&
                    !ZSIPFBExtIn(full, @[@"plist", @"strings", @"stringsdict"])) continue;
                unsigned long long size = [[fm attributesOfItemAtPath:full
                                                                 error:nil][NSFileSize]
                                           unsignedLongLongValue];
                if (size > contentCap) continue;
                if (++scannedFiles > 5000) break;
                NSData *data = [NSData dataWithContentsOfFile:full];
                if (!data) continue;
                NSString *text = nil;
                if (ZSIPFBExtIn(full, @[@"plist", @"strings", @"stringsdict"])) {
                    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                         options:NSPropertyListImmutable
                                                                          format:nil error:nil];
                    if (plist) {
                        NSData *xml = [NSPropertyListSerialization
                            dataWithPropertyList:plist format:NSPropertyListXMLFormat_v1_0
                                         options:0 error:nil];
                        text = xml ? [[NSString alloc] initWithData:xml
                                                           encoding:NSUTF8StringEncoding] : nil;
                    }
                }
                if (!text) text = [[NSString alloc] initWithData:data
                                                         encoding:NSUTF8StringEncoding];
                if (!text) continue;
                NSRange r = [text rangeOfString:query options:NSCaseInsensitiveSearch];
                if (r.location == NSNotFound) continue;
                NSUInteger lineStart = r.location;
                while (lineStart > 0 &&
                       [text characterAtIndex:lineStart - 1] != '\n') lineStart--;
                NSUInteger lineEnd = r.location;
                while (lineEnd < text.length &&
                       [text characterAtIndex:lineEnd] != '\n') lineEnd++;
                NSString *snippet = ZSIPTrim([text substringWithRange:
                    NSMakeRange(lineStart, MIN(lineEnd - lineStart, 160))]);
                NSMutableDictionary *item = [[self itemForPath:full] mutableCopy];
                item[@"snippet"] = snippet;
                (void)state;
                [found addObject:item];
                if (found.count >= 300) break;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.searchGeneration) return;
            self.searchResults = found;
            [self.tableView reloadData];
        });
    });
}

#pragma mark Menus / operations

- (void)changed {
    if (self.state.onChanged) self.state.onChanged();
    if (!self.searching) [self reload];
}

- (NSString *)uniquePathIn:(NSString *)dir name:(NSString *)name {
    NSString *candidate = [dir stringByAppendingPathComponent:name];
    if (![NSFileManager.defaultManager fileExistsAtPath:candidate]) return candidate;
    NSString *base = name.stringByDeletingPathExtension;
    NSString *ext = name.pathExtension;
    for (int i = 2; i < 1000; i++) {
        NSString *n = ext.length ? [NSString stringWithFormat:@"%@ %d.%@", base, i, ext]
                                 : [NSString stringWithFormat:@"%@ %d", base, i];
        candidate = [dir stringByAppendingPathComponent:n];
        if (![NSFileManager.defaultManager fileExistsAtPath:candidate]) return candidate;
    }
    return candidate;
}

- (BOOL)validName:(NSString *)name {
    return name.length && ![name containsString:@"/"] &&
           ![name isEqualToString:@"."] && ![name isEqualToString:@".."];
}

- (void)promptName:(NSString *)title initial:(NSString *)initial
            action:(void (^)(NSString *name))action {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = initial ?: @"";
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حفظ", @"Save")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *x) {
        NSString *name = ZSIPTrim(a.textFields.firstObject.text);
        if (![weakSelf validName:name]) {
            ZSIPFBAlert(weakSelf, ZSIPLoc(@"اسم غير صالح", @"Invalid Name"),
                        ZSIPLoc(@"الاسم لا يكون فارغاً ولا يحتوي /", @"The name cannot be empty or contain /"));
            return;
        }
        action(name);
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                           style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}


- (void)showSmartSearch {
    ZSIPSmartSearchVC *vc = [[ZSIPSmartSearchVC alloc] initWithState:self.state];
    vc.currentFolderPath = self.currentPath;
    __weak typeof(self) weakSelf = self;
    vc.onOpen = ^(NSString *path, NSString *match) {
        // Reuse the existing open/editor-at-match flow for verified paths.
        [weakSelf openItem:[weakSelf itemForPath:path] searchTerm:match];
    };
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)showAddMenu:(UIBarButtonItem *)sender {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"إضافة", @"Add") message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"ملف جديد", @"New File")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        [weakSelf promptName:ZSIPLoc(@"ملف جديد", @"New File") initial:@""
                      action:^(NSString *name) {
            NSString *dest = [weakSelf.currentPath stringByAppendingPathComponent:name];
            if ([NSFileManager.defaultManager fileExistsAtPath:dest]) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"موجود مسبقاً", @"Already Exists"), name);
                return;
            }
            NSError *error = nil;
            if (![@"" writeToFile:dest atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذر الإنشاء", @"Create Failed"),
                            error.localizedDescription ?: @"");
                return;
            }
            [weakSelf changed];
            [weakSelf openItem:[weakSelf itemForPath:dest] searchTerm:nil];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"مجلد جديد", @"New Folder")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        [weakSelf promptName:ZSIPLoc(@"مجلد جديد", @"New Folder") initial:@""
                      action:^(NSString *name) {
            NSString *dest = [weakSelf.currentPath stringByAppendingPathComponent:name];
            NSError *error = nil;
            if (![NSFileManager.defaultManager createDirectoryAtPath:dest
                                         withIntermediateDirectories:NO
                                                          attributes:nil error:&error]) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذر الإنشاء", @"Create Failed"),
                            error.localizedDescription ?: @"");
                return;
            }
            [weakSelf changed];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"استيراد ملف من الملفات", @"Import File from Files")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        weakSelf.importing = YES;
        weakSelf.pendingReplacePath = nil;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
        picker.delegate = weakSelf;
        picker.allowsMultipleSelection = YES;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }]];
    if (self.state.clipboard.count) {
        NSString *title = [NSString stringWithFormat:
            self.state.clipboardCut ? ZSIPLoc(@"نقل هنا (%lu)", @"Move Here (%lu)")
                                    : ZSIPLoc(@"لصق هنا (%lu)", @"Paste Here (%lu)"),
            (unsigned long)self.state.clipboard.count];
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *x) {
            [weakSelf pasteClipboard];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                               style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showMoreMenu:(UIBarButtonItem *)sender {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"ملفات IPA", @"IPA Files") message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"بحث ذكي", @"Smart Search")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        [weakSelf showSmartSearch];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"ترتيب حسب الاسم", @"Sort by Name")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        weakSelf.state.sortMode = 0; [weakSelf reload];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"ترتيب حسب الحجم", @"Sort by Size")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        weakSelf.state.sortMode = 1; [weakSelf reload];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"ترتيب حسب التاريخ", @"Sort by Date")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        weakSelf.state.sortMode = 2; [weakSelf reload];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"ترتيب حسب النوع", @"Sort by Type")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        weakSelf.state.sortMode = 3; [weakSelf reload];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:self.selectionMode
                        ? ZSIPLoc(@"إنهاء التحديد المتعدد", @"End Multi-Select")
                        : ZSIPLoc(@"تحديد متعدد", @"Multi-Select")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *x) {
        [weakSelf toggleSelectionMode];
    }]];
    if ([self trashHasLast]) {
        [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"استعادة آخر حذف", @"Restore Last Deleted")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *x) {
            [weakSelf restoreLastDeleted];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                               style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)toggleSelectionMode {
    self.selectionMode = !self.selectionMode;
    [self.selected removeAllObjects];
    [self rebuildBar];
    [self.tableView reloadData];
}

- (void)pasteClipboard {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *firstError = nil;
    for (NSString *src in [self.state.clipboard copy]) {
        if (!ZSIPFBInsideRoot(self.state, src)) continue;
        NSString *dest = [self uniquePathIn:self.currentPath name:src.lastPathComponent];
        if ([dest hasPrefix:[src stringByAppendingString:@"/"]]) continue;
        NSError *error = nil;
        BOOL ok = self.state.clipboardCut
            ? [fm moveItemAtPath:src toPath:dest error:&error]
            : [fm copyItemAtPath:src toPath:dest error:&error];
        if (!ok && !firstError) firstError = error;
    }
    if (self.state.clipboardCut) [self.state.clipboard removeAllObjects];
    if (firstError)
        ZSIPFBAlert(self, ZSIPLoc(@"تعذر اللصق", @"Paste Failed"),
                    firstError.localizedDescription ?: @"");
    [self changed];
}

- (BOOL)trashHasLast {
    return [NSFileManager.defaultManager
        fileExistsAtPath:[self.state.trashPath stringByAppendingPathComponent:@"last.plist"]];
}

- (void)moveToTrash:(NSArray<NSString *> *)paths {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:self.state.trashPath error:nil];
    [fm createDirectoryAtPath:self.state.trashPath
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray *records = [NSMutableArray array];
    for (NSString *path in paths) {
        NSString *name = [self uniquePathIn:self.state.trashPath
                                       name:path.lastPathComponent].lastPathComponent;
        NSString *dest = [self.state.trashPath stringByAppendingPathComponent:name];
        if ([fm moveItemAtPath:path toPath:dest error:nil])
            [records addObject:@{@"trash": name, @"rel": ZSIPFBRel(self.state, path)}];
    }
    [records writeToFile:[self.state.trashPath stringByAppendingPathComponent:@"last.plist"]
              atomically:YES];
}

- (void)restoreLastDeleted {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *records = [NSArray arrayWithContentsOfFile:
        [self.state.trashPath stringByAppendingPathComponent:@"last.plist"]];
    for (NSDictionary *r in records) {
        NSString *src = [self.state.trashPath stringByAppendingPathComponent:r[@"trash"]];
        NSString *dest = [self.state.rootPath stringByAppendingPathComponent:r[@"rel"]];
        if (!ZSIPFBInsideRoot(self.state, dest)) continue;
        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        dest = [self uniquePathIn:dest.stringByDeletingLastPathComponent
                             name:dest.lastPathComponent];
        [fm moveItemAtPath:src toPath:dest error:nil];
    }
    [fm removeItemAtPath:self.state.trashPath error:nil];
    [self changed];
    ZSIPFBAlert(self, ZSIPLoc(@"تمت الاستعادة", @"Restored"),
                ZSIPLoc(@"أُعيد آخر حذف إلى مكانه داخل IPA.",
                        @"The last deleted item was restored inside the IPA."));
}

- (void)confirmDeletePaths:(NSArray<NSString *> *)paths {
    if (!paths.count) return;
    NSString *names = [[paths valueForKey:@"lastPathComponent"]
                       componentsJoinedByString:@"، "];
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"حذف من IPA؟", @"Delete from IPA?")
                         message:[NSString stringWithFormat:
            ZSIPLoc(@"سيُحذف: %@\nيمكنك استعادة آخر حذف من قائمة ⋯ قبل حذف آخر.",
                    @"Will delete: %@\nYou can restore the last deletion from the ⋯ menu before deleting again."),
            names]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                           style:UIAlertActionStyleDestructive
                                         handler:^(UIAlertAction *x) {
        [weakSelf moveToTrash:paths];
        [weakSelf.selected removeAllObjects];
        [weakSelf changed];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                           style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)deleteSelected {
    [self confirmDeletePaths:[self.selected allObjects]];
}

- (NSURL *)exportURLForPath:(NSString *)path error:(NSError **)error {
    BOOL isDir = NO;
    [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir];
    struct stat st;
    BOOL isLink = lstat(path.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode);
    if (!isDir || isLink) return [NSURL fileURLWithPath:path];
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.zip", path.lastPathComponent]];
    if (!ZSIPWriteIPA(path, tmp, error, nil)) return nil;
    return [NSURL fileURLWithPath:tmp];
}

- (void)exportPaths:(NSArray<NSString *> *)paths sender:(id)sender {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSError *error = nil;
    for (NSString *path in paths) {
        NSURL *url = [self exportURLForPath:path error:&error];
        if (url) [urls addObject:url];
    }
    if (!urls.count) {
        ZSIPFBAlert(self, ZSIPLoc(@"تعذر التصدير", @"Export Failed"),
                    error.localizedDescription ?: @"");
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:urls applicationActivities:nil];
    if ([sender isKindOfClass:UIBarButtonItem.class])
        share.popoverPresentationController.barButtonItem = sender;
    else {
        share.popoverPresentationController.sourceView = self.view;
        share.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:share animated:YES completion:nil];
}

- (void)exportSelected:(UIBarButtonItem *)sender {
    [self exportPaths:[self.selected allObjects] sender:sender];
}

- (void)showInfo:(NSDictionary *)item {
    NSString *path = item[@"path"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *hash = [item[@"dir"] boolValue] || [item[@"link"] boolValue]
            ? nil : ZSIPFBSHA256(path);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDateFormatter *fmt = [NSDateFormatter new];
            fmt.dateStyle = NSDateFormatterMediumStyle;
            fmt.timeStyle = NSDateFormatterShortStyle;
            NSString *message = [NSString stringWithFormat:
                @"%@\n%@: %@\n%@: %@%@",
                item[@"rel"],
                ZSIPLoc(@"الحجم", @"Size"), ZSIPFBSize([item[@"size"] unsignedLongLongValue]),
                ZSIPLoc(@"آخر تعديل", @"Modified"), [fmt stringFromDate:item[@"date"]],
                hash ? [NSString stringWithFormat:@"\nSHA-256:\n%@", hash] : @""];
            UIAlertController *a = [UIAlertController
                alertControllerWithTitle:item[@"name"] message:message
                          preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"نسخ المسار", @"Copy Path")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *x) {
                UIPasteboard.generalPasteboard.string = item[@"rel"];
            }]];
            if (hash)
                [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"نسخ SHA-256", @"Copy SHA-256")
                                                       style:UIAlertActionStyleDefault
                                                     handler:^(UIAlertAction *x) {
                    UIPasteboard.generalPasteboard.string = hash;
                }]];
            [a addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حسناً", @"OK")
                                                   style:UIAlertActionStyleCancel handler:nil]];
            [weakSelf presentViewController:a animated:YES completion:nil];
        });
    });
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    NSDictionary *item = [self visibleItems][indexPath.row];
    NSString *path = item[@"path"];
    BOOL isDir = [item[@"dir"] boolValue];
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    void (^add)(NSString *, NSString *, void (^)(void)) =
        ^(NSString *title, NSString *icon, void (^handler)(void)) {
        [actions addObject:[UIAction actionWithTitle:title
                                                image:[UIImage systemImageNamed:icon]
                                           identifier:nil
                                              handler:^(__unused UIAction *a) { handler(); }]];
    };
    add(ZSIPLoc(@"فتح", @"Open"), @"folder", ^{
        [weakSelf openItem:item searchTerm:nil];
    });
    if (!isDir) {
        add(ZSIPLoc(@"فتح كنص", @"Open as Text"), @"doc.text", ^{
            ZSIPTextEditorVC *vc = [ZSIPTextEditorVC new];
            vc.path = path; vc.state = weakSelf.state;
            [weakSelf.navigationController pushViewController:vc animated:YES];
        });
        add(ZSIPLoc(@"فتح Hex", @"Open Hex"), @"number", ^{
            ZSIPHexVC *vc = [ZSIPHexVC new];
            vc.path = path; vc.state = weakSelf.state;
            [weakSelf.navigationController pushViewController:vc animated:YES];
        });
    }
    add(isDir ? ZSIPLoc(@"تصدير كمجلد ZIP", @"Export Folder as ZIP")
              : ZSIPLoc(@"تصدير / مشاركة", @"Export / Share"),
        @"square.and.arrow.up", ^{
        [weakSelf exportPaths:@[path] sender:nil];
    });
    add(ZSIPLoc(@"إعادة تسمية", @"Rename"), @"pencil", ^{
        [weakSelf promptName:ZSIPLoc(@"إعادة تسمية", @"Rename") initial:item[@"name"]
                      action:^(NSString *name) {
            NSString *dest = [path.stringByDeletingLastPathComponent
                              stringByAppendingPathComponent:name];
            if ([NSFileManager.defaultManager fileExistsAtPath:dest]) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"موجود مسبقاً", @"Already Exists"), name);
                return;
            }
            NSError *error = nil;
            if (![NSFileManager.defaultManager moveItemAtPath:path toPath:dest error:&error]) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذرت إعادة التسمية", @"Rename Failed"),
                            error.localizedDescription ?: @"");
                return;
            }
            [weakSelf changed];
        }];
    });
    add(ZSIPLoc(@"نسخ", @"Copy"), @"doc.on.doc", ^{
        weakSelf.state.clipboard = [NSMutableArray arrayWithObject:path];
        weakSelf.state.clipboardCut = NO;
        ZSIPFBAlert(weakSelf, ZSIPLoc(@"تم النسخ", @"Copied"),
                    ZSIPLoc(@"افتح أي مجلد واضغط + ثم «لصق هنا».",
                            @"Open any folder, tap +, then Paste Here."));
    });
    add(ZSIPLoc(@"قص / نقل", @"Cut / Move"), @"scissors", ^{
        weakSelf.state.clipboard = [NSMutableArray arrayWithObject:path];
        weakSelf.state.clipboardCut = YES;
        ZSIPFBAlert(weakSelf, ZSIPLoc(@"تم القص", @"Cut"),
                    ZSIPLoc(@"افتح مجلد الوجهة واضغط + ثم «نقل هنا».",
                            @"Open the destination folder, tap +, then Move Here."));
    });
    add(ZSIPLoc(@"تكرار", @"Duplicate"), @"plus.square.on.square", ^{
        NSString *dest = [weakSelf uniquePathIn:path.stringByDeletingLastPathComponent
                                           name:path.lastPathComponent];
        NSError *error = nil;
        if (![NSFileManager.defaultManager copyItemAtPath:path toPath:dest error:&error]) {
            ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذر التكرار", @"Duplicate Failed"),
                        error.localizedDescription ?: @"");
            return;
        }
        [weakSelf changed];
    });
    if (!isDir) {
        add(ZSIPLoc(@"استبدال المحتوى", @"Replace Contents"), @"arrow.triangle.2.circlepath", ^{
            weakSelf.pendingReplacePath = path;
            weakSelf.importing = NO;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
            picker.delegate = weakSelf;
            [weakSelf presentViewController:picker animated:YES completion:nil];
        });
    }
    if (isDir) {
        add(ZSIPLoc(@"ضغط ZIP هنا", @"Compress to ZIP Here"), @"archivebox", ^{
            NSString *dest = [weakSelf uniquePathIn:path.stringByDeletingLastPathComponent
                                               name:[path.lastPathComponent
                                                     stringByAppendingPathExtension:@"zip"]];
            NSError *error = nil;
            if (!ZSIPWriteIPA(path, dest, &error, nil)) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذر الضغط", @"Compress Failed"),
                            error.localizedDescription ?: @"");
                return;
            }
            [weakSelf changed];
        });
    }
    if (!isDir && ZSIPFBExtIn(path, @[@"zip", @"ipa", @"jar"])) {
        add(ZSIPLoc(@"فك الضغط هنا", @"Extract Here"), @"archivebox", ^{
            NSString *dest = [weakSelf uniquePathIn:path.stringByDeletingLastPathComponent
                                               name:path.lastPathComponent.stringByDeletingPathExtension];
            NSError *error = nil;
            if (!ZSIPExtractIPA(path, dest, &error, nil)) {
                ZSIPFBAlert(weakSelf, ZSIPLoc(@"تعذر فك الضغط", @"Extract Failed"),
                            error.localizedDescription ?: @"");
                return;
            }
            [weakSelf changed];
        });
    }
    add(ZSIPLoc(@"المعلومات وSHA-256", @"Info & SHA-256"), @"info.circle", ^{
        [weakSelf showInfo:item];
    });
    UIAction *del = [UIAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                        image:[UIImage systemImageNamed:@"trash"]
                                   identifier:nil
                                      handler:^(__unused UIAction *a) {
        [weakSelf confirmDeletePaths:@[path]];
    }];
    del.attributes = UIMenuElementAttributesDestructive;
    [actions addObject:del];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(
                                                        NSArray<UIMenuElement *> *suggested) {
        return [UIMenu menuWithTitle:item[@"name"] children:actions];
    }];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = [self visibleItems][indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *del = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:ZSIPLoc(@"حذف", @"Delete")
                          handler:^(UIContextualAction *a, UIView *v,
                                    void (^completion)(BOOL)) {
        completion(NO);
        [weakSelf confirmDeletePaths:@[item[@"path"]]];
    }];
    UIContextualAction *exportAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:ZSIPLoc(@"تصدير", @"Export")
                          handler:^(UIContextualAction *a, UIView *v,
                                    void (^completion)(BOOL)) {
        completion(YES);
        [weakSelf exportPaths:@[item[@"path"]] sender:nil];
    }];
    exportAction.backgroundColor = UIColor.systemBlueColor;
    UISwipeActionsConfiguration *config =
        [UISwipeActionsConfiguration configurationWithActions:@[del, exportAction]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *firstError = nil;
    if (self.pendingReplacePath) {
        NSURL *url = urls.firstObject;
        NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
        NSError *error = nil;
        if (!data || !ZSIPFBWritePreserving(self.pendingReplacePath, data, &error))
            firstError = error;
        self.pendingReplacePath = nil;
    } else if (self.importing) {
        for (NSURL *url in urls) {
            NSString *dest = [self uniquePathIn:self.currentPath
                                           name:url.lastPathComponent];
            NSError *error = nil;
            if (![fm copyItemAtPath:url.path toPath:dest error:&error] && !firstError)
                firstError = error;
        }
        self.importing = NO;
    }
    if (firstError)
        ZSIPFBAlert(self, ZSIPLoc(@"تعذرت العملية", @"Operation Failed"),
                    firstError.localizedDescription ?: @"");
    [self changed];
}
@end


@interface ZSIPAToolsViewController : UITableViewController
    <UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property (nonatomic, copy) NSString *workRoot;
@property (nonatomic, copy) NSString *appPath;
@property (nonatomic, strong) NSMutableDictionary *info;
@property (nonatomic, copy) NSString *originalIPAName;
@property (nonatomic, strong) NSArray<NSDictionary *> *libraries;
@property (nonatomic, strong) NSArray<NSDictionary *> *savedEntries;
@property (nonatomic, copy) NSString *currentEntryID;
@property (nonatomic, assign) BOOL currentModified;
// YES when the extracted tree has changes the saved .ipa does not (fresh
// import, or an auto-save that failed), so export must package first.
@property (nonatomic, assign) BOOL currentNeedsPackage;
@property (nonatomic, copy) NSString *autoSaveWarning;
@property (nonatomic, strong) UIView *busyOverlay;
@property (nonatomic, strong) UIProgressView *busyProgressView;
@property (nonatomic, strong) UILabel *busyProgressLabel;
@property (nonatomic, assign) ZSIPPickerMode pickerMode;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL librarySelectionMode;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedLibraryPaths;
@property (nonatomic, assign) BOOL fileBrowserDirty;
@property (nonatomic, assign) BOOL homeHeroAnimated;
@end

@implementation ZSIPAToolsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        // The root controller is created when the app starts, so this also
        // cleans up unedited imports left behind by a previous session
        // that was closed/killed before any edit was made.
        [self cleanupUnmodifiedEntries];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(handleWillTerminate)
                                                   name:UIApplicationWillTerminateNotification
                                                 object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)handleWillTerminate {
    [self cleanupUnmodifiedEntries];
    // An import that was never edited is only a hidden copy; do not leave
    // it eating storage after the app closes. Edited entries are kept.
    if (!self.currentModified) [self discardUnmodifiedEntry:self.currentEntryID];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZSIPLoc(@"أدوات IPA", @"IPA Tools");
    self.view.backgroundColor = ZSTheme.backgroundColor;
    [ZSTheme applyToViewController:self];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.selectedLibraryPaths = [NSMutableSet set];
    [self reloadLibraries];
    [self reloadSavedEntries];
    [self updateLibrarySelectionActions];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Pick up language changes and saved entries from a previous session.
    self.title = ZSIPLoc(@"أدوات IPA", @"IPA Tools");
    // Pick up Info.plist edits made in the IPA file browser.
    if (self.appPath) {
        NSData *plistData = [NSData dataWithContentsOfFile:
            [self.appPath stringByAppendingPathComponent:@"Info.plist"]];
        id plist = plistData ? [NSPropertyListSerialization propertyListWithData:plistData
            options:NSPropertyListMutableContainersAndLeaves format:nil error:nil] : nil;
        if ([plist isKindOfClass:NSMutableDictionary.class]) self.info = plist;
    }
    [self reloadSavedEntries];
    [self updateLibrarySelectionActions];
    [self rebuildHomeHeader];
    [self.tableView reloadData];
    if (self.fileBrowserDirty && !self.busy && self.appPath) {
        self.fileBrowserDirty = NO;
        [self runBusy:ZSIPLoc(@"جارٍ حفظ تعديلات الملفات", @"Saving file changes…")
             progress:YES
                 work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
            [self autoSaveWithProgress:progress];
            return YES;
        } done:nil];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.librarySelectionMode)
        [self.navigationController setToolbarHidden:YES animated:animated];
}


#pragma mark - Home hero (no IPA chosen yet)

// Professional home header shown only before an IPA is chosen: a solid
// purple card (no gradient) with a white-glyph icon square, a prominent
// choose-file button wired to the same pickIPA flow as the table row, and
// the most recent saved app when one is stored. Once an IPA is loaded the
// header is removed and the existing tool sections are unchanged.
- (void)rebuildHomeHeader {
    if (self.appPath) {
        self.tableView.tableHeaderView = nil;
        return;
    }
    UIColor *purple = [UIColor colorWithRed:0.42 green:0.20 blue:0.86 alpha:1.0];
    UIColor *deepPurple = [UIColor colorWithRed:0.30 green:0.12 blue:0.66 alpha:1.0];
    CGFloat width = self.tableView.bounds.size.width;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width;
    NSDictionary *recent = self.savedEntries.firstObject;
    NSString *recentName = [recent[@"displayName"] length] ? recent[@"displayName"]
        : ([recent[@"originalIPAName"] length] ? recent[@"originalIPAName"] : nil);
    CGFloat height = recentName.length ? 252 : 224;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    header.backgroundColor = UIColor.clearColor;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16, 8, width - 32, height - 16)];
    card.backgroundColor = purple;
    card.layer.cornerRadius = 22;
    card.clipsToBounds = YES;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [header addSubview:card];

    UIView *iconSquare = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 56, 56)];
    iconSquare.backgroundColor = deepPurple;
    iconSquare.layer.cornerRadius = 16;
    iconSquare.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageView *glyph = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:@"shippingbox.fill"]];
    glyph.tintColor = UIColor.whiteColor;
    glyph.contentMode = UIViewContentModeScaleAspectFit;
    glyph.translatesAutoresizingMaskIntoConstraints = NO;
    [iconSquare addSubview:glyph];
    [card addSubview:iconSquare];

    UILabel *title = [UILabel new];
    title.text = ZSIPLoc(@"أدوات IPA", @"IPA Tools");
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    UILabel *subtitle = [UILabel new];
    subtitle.text = ZSIPLoc(@"افتح أي ملف IPA لفحص التطبيق وتعديل معلوماته وأيقونته وملفاته ومكتباته، ثم تصدير نسخة معدّلة توقّعها بشهادتك.",
                             @"Open any IPA file to inspect the app and edit its info, icon, files and libraries, then export a modified copy to sign with your certificate.");
    subtitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    subtitle.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.88];
    subtitle.numberOfLines = 0;
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:subtitle];

    UIButton *choose = [UIButton buttonWithType:UIButtonTypeSystem];
    [choose setTitle:ZSIPLoc(@"اختيار ملف IPA", @"Choose IPA File")
            forState:UIControlStateNormal];
    [choose setImage:[UIImage systemImageNamed:@"folder.fill.badge.plus"]
            forState:UIControlStateNormal];
    choose.tintColor = purple;
    choose.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    choose.backgroundColor = UIColor.whiteColor;
    choose.layer.cornerRadius = 14;
    choose.clipsToBounds = YES;
    choose.semanticContentAttribute = UISemanticContentAttributeUnspecified;
    choose.translatesAutoresizingMaskIntoConstraints = NO;
    [choose addTarget:self action:@selector(pickIPA)
     forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:choose];

    UILabel *recentLabel = [UILabel new];
    if (recentName.length) {
        recentLabel.text = [NSString stringWithFormat:
            ZSIPLoc(@"آخر تطبيق محفوظ: %@ — تجده في قسم التطبيقات المعدّلة المحفوظة بالأسفل.",
                    @"Most recent saved app: %@ — find it in Saved Edited Apps below."),
            recentName];
        recentLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        recentLabel.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.82];
        recentLabel.numberOfLines = 2;
        recentLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:recentLabel];
    }

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [iconSquare.topAnchor constraintEqualToAnchor:card.topAnchor constant:18],
        [iconSquare.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [iconSquare.widthAnchor constraintEqualToConstant:56],
        [iconSquare.heightAnchor constraintEqualToConstant:56],
        [glyph.centerXAnchor constraintEqualToAnchor:iconSquare.centerXAnchor],
        [glyph.centerYAnchor constraintEqualToAnchor:iconSquare.centerYAnchor],
        [glyph.widthAnchor constraintEqualToConstant:30],
        [glyph.heightAnchor constraintEqualToConstant:30],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [title.leadingAnchor constraintEqualToAnchor:iconSquare.trailingAnchor constant:14],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:4],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [choose.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:16],
        [choose.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [choose.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [choose.heightAnchor constraintEqualToConstant:52],
    ]];
    if (recentName.length) {
        [constraints addObjectsFromArray:@[
            [recentLabel.topAnchor constraintEqualToAnchor:choose.bottomAnchor constant:10],
            [recentLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
            [recentLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        ]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    self.tableView.tableHeaderView = header;
    if (!self.homeHeroAnimated) {
        self.homeHeroAnimated = YES;
        card.alpha = 0;
        card.transform = CGAffineTransformMakeTranslation(0, 10);
        [UIView animateWithDuration:0.45 delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            card.alpha = 1;
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}


- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [weakSelf rebuildHomeHeader];
    }];
}

- (void)updateLibrarySelectionActions {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateLibrarySelectionActions]; });
        return;
    }
    if (!self.selectedLibraryPaths) self.selectedLibraryPaths = [NSMutableSet set];
    NSMutableSet<NSString *> *valid = [NSMutableSet set];
    for (NSDictionary *library in self.libraries ?: @[]) [valid addObject:library[@"path"]];
    [self.selectedLibraryPaths intersectSet:valid];
    if (!self.libraries.count) self.librarySelectionMode = NO;
    UIBarButtonItem *select = [[UIBarButtonItem alloc]
        initWithTitle:self.librarySelectionMode ? ZSIPLoc(@"إلغاء", @"Cancel")
                                                : ZSIPLoc(@"تحديد متعدد", @"Multi-Select")
                style:UIBarButtonItemStylePlain target:self
               action:@selector(toggleLibrarySelectionMode)];
    self.navigationItem.rightBarButtonItem = self.libraries.count ? select : nil;
    if (self.librarySelectionMode) {
        UIBarButtonItem *all = [[UIBarButtonItem alloc]
            initWithTitle:ZSIPLoc(@"تحديد الكل", @"Select All") style:UIBarButtonItemStylePlain
                   target:self action:@selector(selectAllLibraries)];
        UIBarButtonItem *deleteAll = [[UIBarButtonItem alloc]
            initWithTitle:ZSIPLoc(@"حذف الكل", @"Delete All") style:UIBarButtonItemStylePlain
                   target:self action:@selector(confirmDeleteAllLibraries)];
        deleteAll.tintColor = UIColor.systemRedColor;
        UIBarButtonItem *space = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
        UIBarButtonItem *remove = [[UIBarButtonItem alloc]
            initWithTitle:[NSString stringWithFormat:ZSIPLoc(@"حذف (%lu)", @"Delete (%lu)"),
                           (unsigned long)self.selectedLibraryPaths.count]
                    style:UIBarButtonItemStylePlain target:self
                   action:@selector(confirmDeleteSelectedLibraries)];
        remove.enabled = self.selectedLibraryPaths.count > 0;
        remove.tintColor = UIColor.systemRedColor;
        self.toolbarItems = @[all, space, deleteAll, space, remove];
    } else {
        self.toolbarItems = @[];
    }
    [self.navigationController setToolbarHidden:!self.librarySelectionMode animated:YES];
}

- (void)toggleLibrarySelectionMode {
    self.librarySelectionMode = !self.librarySelectionMode;
    [self.selectedLibraryPaths removeAllObjects];
    [self updateLibrarySelectionActions];
    [self.tableView reloadData];
}

- (void)selectAllLibraries {
    for (NSDictionary *library in self.libraries ?: @[])
        [self.selectedLibraryPaths addObject:library[@"path"]];
    [self updateLibrarySelectionActions];
    [self.tableView reloadData];
}

- (NSArray<NSDictionary *> *)selectedLibraries {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (NSDictionary *library in self.libraries ?: @[])
        if ([self.selectedLibraryPaths containsObject:library[@"path"]])
            [result addObject:library];
    return result;
}

- (void)showBusy:(NSString *)title {
    self.busy = YES;
    if (!self.busyOverlay) {
        UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
        overlay.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIActivityIndicatorView *spinner =
            [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        spinner.color = UIColor.whiteColor;
        spinner.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *label = [UILabel new];
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.tag = 7;
        label.numberOfLines = 2;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        UIProgressView *progressView =
            [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        progressView.trackTintColor = [UIColor.whiteColor colorWithAlphaComponent:0.3];
        progressView.progressTintColor = UIColor.whiteColor;
        progressView.hidden = YES;
        progressView.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *progressLabel = [UILabel new];
        progressLabel.textColor = UIColor.whiteColor;
        progressLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
        progressLabel.textAlignment = NSTextAlignmentCenter;
        progressLabel.hidden = YES;
        progressLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [overlay addSubview:spinner];
        [overlay addSubview:label];
        [overlay addSubview:progressView];
        [overlay addSubview:progressLabel];
        [NSLayoutConstraint activateConstraints:@[
            [spinner.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
            [spinner.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor constant:-64],
            [label.topAnchor constraintEqualToAnchor:spinner.bottomAnchor constant:14],
            [label.leadingAnchor constraintEqualToAnchor:overlay.leadingAnchor constant:24],
            [label.trailingAnchor constraintEqualToAnchor:overlay.trailingAnchor constant:-24],
            [progressView.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:16],
            [progressView.leadingAnchor constraintEqualToAnchor:overlay.leadingAnchor constant:48],
            [progressView.trailingAnchor constraintEqualToAnchor:overlay.trailingAnchor constant:-48],
            [progressLabel.topAnchor constraintEqualToAnchor:progressView.bottomAnchor constant:10],
            [progressLabel.leadingAnchor constraintEqualToAnchor:overlay.leadingAnchor constant:24],
            [progressLabel.trailingAnchor constraintEqualToAnchor:overlay.trailingAnchor constant:-24],
        ]];
        [spinner startAnimating];
        self.busyOverlay = overlay;
        self.busyProgressView = progressView;
        self.busyProgressLabel = progressLabel;
    }
    ((UILabel *)[self.busyOverlay viewWithTag:7]).text = title;
    self.busyProgressView.hidden = YES;
    self.busyProgressView.progress = 0;
    self.busyProgressLabel.hidden = YES;
    self.busyProgressLabel.text = nil;
    self.busyOverlay.frame = self.view.bounds;
    [self.view addSubview:self.busyOverlay];
    self.view.userInteractionEnabled = NO;
}

- (void)hideBusy {
    self.busy = NO;
    [self.busyOverlay removeFromSuperview];
    self.view.userInteractionEnabled = YES;
}

- (void)alert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حسناً", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setBusyStage:(NSString *)title {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.busy) ((UILabel *)[self.busyOverlay viewWithTag:7]).text = title;
    });
}

- (void)updateBusyProgressFraction:(double)fraction
                              done:(unsigned long long)done
                             total:(unsigned long long)total {
    if (!self.busy) return;
    self.busyProgressLabel.hidden = NO;
    if (fraction >= 0) {
        self.busyProgressView.hidden = NO;
        [self.busyProgressView setProgress:(float)MIN(MAX(fraction, 0), 1) animated:YES];
        NSInteger percent = (NSInteger)lround(MIN(MAX(fraction, 0), 1) * 100);
        self.busyProgressLabel.text = total
            ? [NSString stringWithFormat:@"%ld%% · %@ / %@", (long)percent,
               [self sizeText:done], [self sizeText:total]]
            : [NSString stringWithFormat:@"%ld%%", (long)percent];
    } else {
        // Total size unknown: byte counter only, no misleading percentage.
        self.busyProgressView.hidden = YES;
        self.busyProgressLabel.text = [self sizeText:done];
    }
}

// Progress reporter handed to background work; throttled to whole-percent
// (or whole-megabyte, when the total is unknown) changes.
- (ZSIPProgressBlock)busyProgressReporter {
    __weak typeof(self) weakSelf = self;
    __block NSInteger lastShown = -1;
    return ^(double fraction, unsigned long long done, unsigned long long total) {
        NSInteger shown = fraction >= 0
            ? (NSInteger)lround(MIN(MAX(fraction, 0), 1) * 100)
            : (NSInteger)(done / (1024 * 1024));
        if (shown == lastShown && fraction < 1) return;
        lastShown = shown;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf updateBusyProgressFraction:fraction done:done total:total];
        });
    };
}

- (void)runBusy:(NSString *)title
       progress:(BOOL)showProgress
           work:(BOOL (^)(ZSIPProgressBlock progress, NSError **error))work
           done:(void (^)(void))done {
    if (self.busy) return;
    self.autoSaveWarning = nil;
    [self showBusy:title];
    ZSIPProgressBlock reporter = nil;
    if (showProgress) reporter = [self busyProgressReporter];
    if (reporter) reporter(0, 0, 0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL ok = work(reporter, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideBusy];
            if (ok) {
                if (self.autoSaveWarning) {
                    NSString *warning = self.autoSaveWarning;
                    self.autoSaveWarning = nil;
                    UIAlertController *alert = [UIAlertController
                        alertControllerWithTitle:ZSIPLoc(@"تعذر الحفظ التلقائي", @"Auto-Save Failed")
                                         message:warning
                                  preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حسناً", @"OK")
                                                               style:UIAlertActionStyleDefault
                                                             handler:^(UIAlertAction *action) {
                        if (done) done();
                    }]];
                    [self presentViewController:alert animated:YES completion:nil];
                } else if (done) {
                    done();
                }
            } else {
                [self alert:ZSIPLoc(@"تعذرت العملية", @"Operation Failed") message:error.localizedDescription ?: ZSIPLoc(@"خطأ غير معروف", @"Unknown error")];
            }
            [self reloadLibraries];
            [self reloadSavedEntries];
            [self updateLibrarySelectionActions];
            [self.tableView reloadData];
        });
    });
}

- (void)runBusy:(NSString *)title work:(BOOL (^)(NSError **error))work done:(void (^)(void))done {
    [self runBusy:title progress:NO
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) { return work(error); }
             done:done];
}

- (NSString *)executablePath {
    NSString *name = self.info[@"CFBundleExecutable"];
    return name.length ? [self.appPath stringByAppendingPathComponent:name] : nil;
}

- (NSString *)displayName {
    return self.info[@"CFBundleDisplayName"] ?: self.info[@"CFBundleName"] ?: @"";
}

#pragma mark - Saved edited apps

// Every imported IPA lives in Documents/IPATools/Saved/<id>/ with its
// extracted tree, a meta.plist, and — once modified — the auto-saved
// modified .ipa. Edited entries are listed in the table so they can be
// reopened, edited further, or shared without picking the file again.
- (NSString *)savedRoot {
    return [[ZSIPDocs() stringByAppendingPathComponent:@"IPATools"]
            stringByAppendingPathComponent:@"Saved"];
}

- (NSString *)entryDirectoryForID:(NSString *)entryID {
    return entryID.length ? [[self savedRoot] stringByAppendingPathComponent:entryID] : nil;
}

- (NSDictionary *)metaForEntryDirectory:(NSString *)directory {
    NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:
                          [directory stringByAppendingPathComponent:@"meta.plist"]];
    return [meta isKindOfClass:NSDictionary.class] ? meta : nil;
}

- (NSString *)savedIPAPathForEntry:(NSDictionary *)entry {
    NSString *fileName = entry[@"ipaFileName"];
    NSString *directory = [self entryDirectoryForID:entry[@"id"]];
    if (!directory || ![fileName isKindOfClass:NSString.class] || !fileName.length) return nil;
    return [directory stringByAppendingPathComponent:fileName];
}

// Marker file present while the extracted tree has changes the saved
// .ipa does not (an edit whose auto-save packaging failed, or a mutation
// that failed part-way). It survives closing the app, unlike the
// in-memory currentNeedsPackage flag, so sharing after a restart — or
// from the saved list after switching to another app — can never
// silently send the older saved .ipa: it must repackage first, and a
// packaging failure surfaces as an error instead of sharing stale data.
- (NSString *)needsPackageMarkerPathForDirectory:(NSString *)directory {
    return directory ? [directory stringByAppendingPathComponent:@".needs-package"] : nil;
}

// The saved .ipa file name inside an entry directory, ignoring the
// temporary packaging file. Newest wins if several are left behind.
- (NSString *)savedIPAFileNameInDirectory:(NSString *)directory {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *item in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        if (![item hasSuffix:@".ipa"] || [item isEqualToString:@".autosave-tmp.ipa"]) continue;
        NSDate *date = [fm attributesOfItemAtPath:[directory stringByAppendingPathComponent:item]
                                            error:nil].fileModificationDate;
        if (!best || (date && (!bestDate || [date compare:bestDate] == NSOrderedDescending))) {
            best = item;
            bestDate = date;
        }
    }
    return best;
}

- (BOOL)entryDirectoryNeedsPackage:(NSString *)directory
                              meta:(NSDictionary *)meta
                           ipaPath:(NSString *)ipaPath {
    if (!directory) return YES;
    if ([meta[@"needsPackage"] boolValue]) return YES;
    if ([NSFileManager.defaultManager
            fileExistsAtPath:[self needsPackageMarkerPathForDirectory:directory]])
        return YES;
    // Entries saved before the marker existed: a failed auto-save rewrote
    // meta (updatedAt) after the failure, while a successful one writes
    // meta immediately after moving the new .ipa into place. A meta much
    // newer than the saved .ipa therefore means the .ipa is stale.
    NSDate *updatedAt = [meta[@"updatedAt"] isKindOfClass:NSDate.class] ? meta[@"updatedAt"] : nil;
    NSDate *ipaDate = ipaPath ? [NSFileManager.defaultManager
        attributesOfItemAtPath:ipaPath error:nil].fileModificationDate : nil;
    if (updatedAt && ipaDate && [updatedAt timeIntervalSinceDate:ipaDate] > 3.0) return YES;
    return NO;
}

// Mark the current entry as having changes the saved .ipa does not, and
// persist that before mutating anything, so a failure part-way through
// an edit (or while packaging it) can never make share send the old
// saved .ipa as if it contained the edit.
- (void)markCurrentEntryNeedsPackage {
    self.currentModified = YES;
    self.currentNeedsPackage = YES;
    NSString *directory = [self entryDirectoryForID:self.currentEntryID];
    if (directory) {
        [NSFileManager.defaultManager createDirectoryAtPath:directory
                                withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSData data] writeToFile:[self needsPackageMarkerPathForDirectory:directory]
                           options:0 error:nil];
    }
    [self writeMetaForCurrentEntry:nil];
}

- (BOOL)writeMetaForCurrentEntry:(NSError **)error {
    NSString *directory = [self entryDirectoryForID:self.currentEntryID];
    if (!directory) return YES;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary *meta = [[self metaForEntryDirectory:directory] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    meta[@"id"] = self.currentEntryID;
    meta[@"displayName"] = self.displayName;
    meta[@"bundleID"] = self.info[@"CFBundleIdentifier"] ?: @"";
    meta[@"version"] = self.info[@"CFBundleShortVersionString"] ?: @"";
    meta[@"build"] = self.info[@"CFBundleVersion"] ?: @"";
    meta[@"originalIPAName"] = self.originalIPAName ?: @"";
    meta[@"modified"] = @(self.currentModified);
    meta[@"needsPackage"] = @(self.currentNeedsPackage);
    meta[@"updatedAt"] = [NSDate date];
    NSString *ipaPath = [self savedIPAPathForEntry:meta];
    if (ipaPath && [fm fileExistsAtPath:ipaPath]) {
        meta[@"size"] = @([[fm attributesOfItemAtPath:ipaPath error:nil][NSFileSize]
                           unsignedLongLongValue]);
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:error];
    if (!data) return NO;
    return [data writeToFile:[directory stringByAppendingPathComponent:@"meta.plist"]
                     options:NSDataWritingAtomic error:error];
}

- (void)reloadSavedEntries {
    [self cleanupUnmodifiedEntries];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:[self savedRoot] error:nil]) {
        NSString *directory = [[self savedRoot] stringByAppendingPathComponent:name];
        NSDictionary *meta = [self metaForEntryDirectory:directory];
        NSString *ipaFileName = [self savedIPAFileNameInDirectory:directory];
        BOOL hasMarker = [fm fileExistsAtPath:
                          [self needsPackageMarkerPathForDirectory:directory]];
        if (!meta) {
            // No meta but a saved .ipa exists (meta write failed or was
            // lost): surface it instead of leaving a hidden copy eating
            // storage with no way to share or delete it.
            if (!ipaFileName) continue;
            NSString *ipaPath = [directory stringByAppendingPathComponent:ipaFileName];
            NSString *displayName = ipaFileName.stringByDeletingPathExtension;
            if ([displayName hasSuffix:@"-modified"])
                displayName = [displayName substringToIndex:displayName.length - @"-modified".length];
            meta = @{@"displayName": displayName ?: @"",
                     @"ipaFileName": ipaFileName,
                     @"modified": @YES,
                     @"updatedAt": [fm attributesOfItemAtPath:ipaPath error:nil]
                                       .fileModificationDate ?: [NSDate distantPast]};
        } else if (![meta[@"modified"] boolValue] && !hasMarker && !ipaFileName) {
            continue; // plain unedited import; cleanup removes it
        }
        NSMutableDictionary *entry = [meta mutableCopy];
        entry[@"id"] = name;
        // An entry with a saved .ipa or a needs-package marker was edited
        // even if its meta still says otherwise (meta write failed).
        entry[@"modified"] = @YES;
        if (![entry[@"ipaFileName"] length] && ipaFileName)
            entry[@"ipaFileName"] = ipaFileName;
        NSString *ipaPath = [self savedIPAPathForEntry:entry];
        BOOL ipaExists = ipaPath && [fm fileExistsAtPath:ipaPath];
        entry[@"ipaExists"] = @(ipaExists);
        entry[@"needsPackage"] = @([self entryDirectoryNeedsPackage:directory
                                                                meta:entry
                                                             ipaPath:ipaPath]);
        if (ipaExists) {
            entry[@"size"] = @([[fm attributesOfItemAtPath:ipaPath error:nil][NSFileSize]
                                unsignedLongLongValue]);
        } else {
            [entry removeObjectForKey:@"size"];
        }
        [entries addObject:entry];
    }
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSDate *dateA = [a[@"updatedAt"] isKindOfClass:NSDate.class] ? a[@"updatedAt"] : [NSDate distantPast];
        NSDate *dateB = [b[@"updatedAt"] isKindOfClass:NSDate.class] ? b[@"updatedAt"] : [NSDate distantPast];
        return [dateB compare:dateA];
    }];
    self.savedEntries = entries;
}

// Discard a previous import that was never modified, so unedited copies do
// not pile up. Anything edited — modified meta, a needs-package marker,
// or a saved .ipa — is always kept.
- (void)discardUnmodifiedEntry:(NSString *)entryID {
    if (!entryID.length) return;
    NSString *directory = [self entryDirectoryForID:entryID];
    NSDictionary *meta = [self metaForEntryDirectory:directory];
    if ([meta[@"modified"] boolValue]) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:[self needsPackageMarkerPathForDirectory:directory]]) return;
    if ([self savedIPAFileNameInDirectory:directory]) return;
    [fm removeItemAtPath:directory error:nil];
}

// Remove unedited imports left behind by a previous session (imported,
// never edited, app closed) plus stale temporary packaging files. The
// entry currently open is kept; while work is running nothing is
// touched, because an import in progress has no meta yet and is not yet
// the current entry.
- (void)cleanupUnmodifiedEntries {
    if (self.busy) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:[self savedRoot] error:nil]) {
        NSString *directory = [[self savedRoot] stringByAppendingPathComponent:name];
        [fm removeItemAtPath:[directory stringByAppendingPathComponent:@".autosave-tmp.ipa"]
                       error:nil];
        if ([name isEqualToString:self.currentEntryID]) continue;
        [self discardUnmodifiedEntry:name];
    }
}

- (NSString *)sanitizedIPAFileName {
    NSString *baseName = self.displayName.length ? self.displayName
        : self.originalIPAName.stringByDeletingPathExtension;
    if (!baseName.length) baseName = @"App";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    baseName = [[baseName componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"-"];
    return [NSString stringWithFormat:@"%@-modified.ipa", baseName];
}

// Sign and package the current extracted tree into the entry's saved .ipa.
// This is both the auto-save after every modification and the export
// packaging, so the saved file is always share-ready.
- (BOOL)packageCurrentIPAWithProgress:(ZSIPProgressBlock)progress error:(NSError **)error {
    NSString *directory = [self entryDirectoryForID:self.currentEntryID];
    NSString *extracted = [self.workRoot stringByAppendingPathComponent:@"extracted"];
    if (!directory || !self.appPath) return ZSIPFail(error, ZSIPLoc(@"لا يوجد تطبيق مفتوح", @"No app is open"));
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:[self.appPath stringByAppendingPathComponent:@"embedded.mobileprovision"] error:nil];
    [fm removeItemAtPath:[self.appPath stringByAppendingPathComponent:@"SC_Info"] error:nil];
    // Sign nested bundles first, then the main app.
    NSMutableArray<NSString *> *bundles = [NSMutableArray array];
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:self.appPath];
    NSString *rel;
    while ((rel = [e nextObject])) {
        if ([rel hasSuffix:@".appex"] || [rel hasSuffix:@".framework"] || [rel hasSuffix:@".app"])
            [bundles addObject:[self.appPath stringByAppendingPathComponent:rel]];
    }
    [bundles sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [@(b.length) compare:@(a.length)];
    }];
    NSUInteger bundleIndex = 0;
    for (NSString *bundle in bundles) {
        NSError *bundleError = nil;
        if (![self signBundle:bundle error:&bundleError]) {
            // A nested bundle that cannot be re-signed should not block
            // export; the user's signer will handle it.
            NSLog(@"IPATools: nested sign failed for %@: %@", bundle, bundleError);
        }
        bundleIndex++;
        if (progress) progress(0.15 * (double)bundleIndex / (double)MAX(bundles.count, 1), 0, 0);
    }
    if (![self signBundle:self.appPath error:error]) return NO;
    if (progress) progress(0.15, 0, 0);
    // Package to a temporary file first so a failed auto-save never
    // destroys the previously saved .ipa.
    NSString *temporary = [directory stringByAppendingPathComponent:@".autosave-tmp.ipa"];
    ZSIPProgressBlock writeProgress = nil;
    if (progress) {
        writeProgress = ^(double fraction, unsigned long long done, unsigned long long total) {
            double mapped = fraction >= 0 ? 0.15 + 0.85 * fraction : -1;
            progress(mapped, done, total);
        };
    }
    if (!ZSIPWriteIPA(extracted, temporary, error, writeProgress)) return NO;
    NSString *fileName = [self sanitizedIPAFileName];
    NSString *output = [directory stringByAppendingPathComponent:fileName];
    for (NSString *item in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        if ([item hasSuffix:@".ipa"] && ![item isEqualToString:fileName] &&
            ![item isEqualToString:temporary.lastPathComponent])
            [fm removeItemAtPath:[directory stringByAppendingPathComponent:item] error:nil];
    }
    [fm removeItemAtPath:output error:nil];
    if (![fm moveItemAtPath:temporary toPath:output error:error]) return NO;
    self.currentModified = YES;
    self.currentNeedsPackage = NO;
    // Record the file name in meta before the general meta write.
    NSMutableDictionary *meta = [[self metaForEntryDirectory:directory] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    meta[@"ipaFileName"] = fileName;
    NSData *metaData = [NSPropertyListSerialization dataWithPropertyList:meta
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0 error:nil];
    [metaData writeToFile:[directory stringByAppendingPathComponent:@"meta.plist"]
                  options:NSDataWritingAtomic error:nil];
    if (![self writeMetaForCurrentEntry:error]) {
        // The new .ipa is in place but its state could not be recorded;
        // keep the needs-package marker so share repackages (or errors)
        // instead of trusting a file whose state is unrecorded.
        self.currentNeedsPackage = YES;
        return NO;
    }
    [fm removeItemAtPath:[self needsPackageMarkerPathForDirectory:directory] error:nil];
    return YES;
}

// Auto-save after a modification. A packaging failure does not undo the
// modification: the entry is still marked modified (so it stays listed and
// reopenable) and export will retry packaging, but the user is warned.
- (void)autoSaveWithProgress:(ZSIPProgressBlock)progress {
    [self markCurrentEntryNeedsPackage];
    [self setBusyStage:ZSIPLoc(@"جارٍ الحفظ التلقائي", @"Auto-saving…")];
    NSError *saveError = nil;
    if (![self packageCurrentIPAWithProgress:progress error:&saveError]) {
        self.autoSaveWarning = [NSString stringWithFormat:
            ZSIPLoc(@"تم تطبيق التعديل وحفظه داخل التطبيق، لكن تعذر تجهيز ملف IPA المعدّل: %@",
                    @"The change was applied and saved in the app, but the modified IPA could not be packaged: %@"),
            saveError.localizedDescription ?: ZSIPLoc(@"خطأ غير معروف", @"Unknown error")];
        // Persist the stale state again: the saved .ipa (if any) is the
        // previous version and must not be shared as the new edit.
        [self markCurrentEntryNeedsPackage];
    }
}

- (void)reloadLibraries {
    if (!self.appPath) { self.libraries = @[]; return; }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *result = [NSMutableArray array];
    NSArray<NSString *> *loadedNames = ZSIPLoadedLibraryNames(self.executablePath ?: @"");
    // Resolve the main executable's load commands to real files so a
    // library is only marked injected when a command actually points at
    // it, not merely when another library shares its file name.
    NSMutableSet<NSString *> *loadedPaths = [NSMutableSet set];
    NSMutableArray<NSString *> *mainRPaths = [NSMutableArray array];
    NSData *executableData = self.executablePath
        ? [NSData dataWithContentsOfFile:self.executablePath] : nil;
    NSMutableArray<NSValue *> *executableSlices = [NSMutableArray array];
    if (executableData && ZSIPParseSlices(executableData, executableSlices, nil)) {
        for (NSValue *value in executableSlices) {
            ZSIPSlice slice;
            [value getValue:&slice];
            NSData *sliceData = [executableData subdataWithRange:NSMakeRange(slice.offset, slice.size)];
            if (!ZSIPIsARM64Slice(sliceData, NULL)) continue;
            for (NSDictionary *command in ZSIPLoadCommands(sliceData)) {
                if ([command[@"cmd"] unsignedIntValue] == LC_RPATH && [command[@"name"] length])
                    [mainRPaths addObject:command[@"name"]];
            }
        }
    }
    for (NSString *loadName in loadedNames) {
        [loadedPaths addObjectsFromArray:ZSIPLoadNameCandidates(
            loadName, self.appPath, self.executablePath ?: @"", mainRPaths)];
    }
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *frameworks = [self.appPath stringByAppendingPathComponent:@"Frameworks"];
    if ([fm fileExistsAtPath:frameworks]) [roots addObject:frameworks];
    [roots addObject:self.appPath];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *root in roots) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil]) {
            NSString *full = [root stringByAppendingPathComponent:name];
            BOOL isFramework = [name hasSuffix:@".framework"];
            BOOL isDylib = [name hasSuffix:@".dylib"];
            if (!isFramework && !isDylib) continue;
            if ([seen containsObject:full]) continue;
            [seen addObject:full];
            unsigned long long size = 0;
            if (isFramework) {
                NSDirectoryEnumerator *e = [fm enumeratorAtPath:full];
                NSString *rel;
                while ((rel = [e nextObject])) {
                    NSDictionary *attrs = [fm attributesOfItemAtPath:[full stringByAppendingPathComponent:rel] error:nil];
                    if ([attrs[NSFileType] isEqualToString:NSFileTypeRegular])
                        size += [attrs[NSFileSize] unsignedLongLongValue];
                }
            } else {
                size = [[fm attributesOfItemAtPath:full error:nil][NSFileSize] unsignedLongLongValue];
            }
            NSString *binaryPath = ZSIPLibraryBinaryPath(full, isFramework);
            BOOL injected = [loadedPaths containsObject:ZSIPStandardPath(binaryPath)];
            if (!injected) {
                // Bare-name load commands cannot be resolved to a file;
                // keep the old name match for those only.
                for (NSString *loadName in loadedNames) {
                    if (![loadName containsString:@"/"] &&
                        [loadName isEqualToString:binaryPath.lastPathComponent])
                        injected = YES;
                }
            }
            NSString *relativePath = [full hasPrefix:[self.appPath stringByAppendingString:@"/"]]
                ? [full substringFromIndex:self.appPath.length + 1] : name;
            [result addObject:@{@"name": name, @"path": full, @"size": @(size),
                                @"framework": @(isFramework), @"injected": @(injected),
                                @"relativePath": relativePath, @"binaryPath": binaryPath}];
        }
    }
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] compare:b[@"name"]];
    }];
    self.libraries = result;
}

- (UIImage *)currentIcon {
    if (!self.appPath) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil;
    unsigned long long bestSize = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:self.appPath error:nil]) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"png"]) continue;
        if (![name.lowercaseString containsString:@"appicon"] &&
            ![name.lowercaseString containsString:@"icon"]) continue;
        unsigned long long size = [[fm attributesOfItemAtPath:[self.appPath stringByAppendingPathComponent:name]
                                                        error:nil][NSFileSize] unsignedLongLongValue];
        if (size > bestSize) { bestSize = size; best = name; }
    }
    if (!best) return nil;
    UIImage *image = [UIImage imageWithContentsOfFile:[self.appPath stringByAppendingPathComponent:best]];
    if (!image) return nil;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(44, 44)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, 44, 44)];
    }];
}

#pragma mark - Table

- (NSArray<NSNumber *> *)sectionKinds {
    NSMutableArray<NSNumber *> *kinds = [NSMutableArray array];
    if (!self.appPath) {
        // No duplicate choose row: the hero banner button is the entry.
        [kinds addObject:@(ZSIPSectionPreview)];
    } else {
        [kinds addObjectsFromArray:@[@(ZSIPSectionApp), @(ZSIPSectionEdit),
                                     @(ZSIPSectionLibraries), @(ZSIPSectionExport)]];
    }
    if (self.savedEntries.count) [kinds addObject:@(ZSIPSectionSaved)];
    return kinds;
}

- (ZSIPSectionKind)sectionKindAtIndex:(NSInteger)section {
    NSArray<NSNumber *> *kinds = [self sectionKinds];
    return section < (NSInteger)kinds.count ? (ZSIPSectionKind)kinds[section].integerValue
                                           : ZSIPSectionPreview;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self sectionKinds].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ([self sectionKindAtIndex:section]) {
        case ZSIPSectionPreview: return ZSIPLoc(@"ما الذي يمكنك فعله بعد اختيار الملف؟", @"What You Can Do After Choosing a File");
        case ZSIPSectionApp: return ZSIPLoc(@"التطبيق", @"App");
        case ZSIPSectionEdit: return ZSIPLoc(@"تعديل", @"Edit");
        case ZSIPSectionLibraries: return ZSIPLoc(@"المكتبات والأطر", @"Libraries & Frameworks");
        case ZSIPSectionExport: return ZSIPLoc(@"تصدير", @"Export");
        case ZSIPSectionSaved: return ZSIPLoc(@"التطبيقات المعدّلة المحفوظة", @"Saved Edited Apps");
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ([self sectionKindAtIndex:section]) {
        case ZSIPSectionApp: return 6;
        case ZSIPSectionEdit: return 6;
        case ZSIPSectionLibraries: return self.libraries.count + 2;
        case ZSIPSectionExport: return 1;
        case ZSIPSectionSaved: return self.savedEntries.count;
        case ZSIPSectionPreview: return 6;
    }
    return 0;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self sectionKindAtIndex:indexPath.section] == ZSIPSectionSaved;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete &&
        indexPath.row < (NSInteger)self.savedEntries.count)
        [self confirmDeleteSavedEntry:self.savedEntries[indexPath.row]];
}

// Swipe/long-press menus are not covered by the global label/alert
// translation, so their titles go through ZSIPLoc like every other
// string in this file; otherwise they stayed in the device language
// (Arabic) while the app was in English mode.
- (NSString *)tableView:(UITableView *)tableView
    titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    return ZSIPLoc(@"حذف", @"Delete");
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self sectionKindAtIndex:indexPath.section] != ZSIPSectionSaved ||
        indexPath.row >= (NSInteger)self.savedEntries.count)
        return nil;
    NSDictionary *entry = self.savedEntries[indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:ZSIPLoc(@"حذف", @"Delete")
                          handler:^(UIContextualAction *action, UIView *sourceView,
                                    void (^completionHandler)(BOOL)) {
        completionHandler(NO); // confirmation alert decides
        [weakSelf confirmDeleteSavedEntry:entry];
    }];
    UISwipeActionsConfiguration *configuration =
        [UISwipeActionsConfiguration configurationWithActions:@[delete]];
    configuration.performsFirstActionWithFullSwipe = NO;
    return configuration;
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (self.busy) return nil;
    ZSIPSectionKind kind = [self sectionKindAtIndex:indexPath.section];
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    NSString *menuTitle = nil;
    if (kind == ZSIPSectionSaved && indexPath.row < (NSInteger)self.savedEntries.count) {
        NSDictionary *entry = self.savedEntries[indexPath.row];
        menuTitle = [entry[@"displayName"] length] ? entry[@"displayName"]
                                                   : entry[@"originalIPAName"];
        [actions addObject:[UIAction actionWithTitle:ZSIPLoc(@"فتح وتعديل", @"Open & Edit")
                                                image:[UIImage systemImageNamed:@"folder"]
                                           identifier:nil
                                              handler:^(__unused UIAction *action) {
            [weakSelf openSavedEntry:entry shareAfter:NO];
        }]];
        [actions addObject:[UIAction actionWithTitle:ZSIPLoc(@"مشاركة IPA المعدّل", @"Share Modified IPA")
                                                image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                           identifier:nil
                                              handler:^(__unused UIAction *action) {
            [weakSelf shareSavedEntry:entry];
        }]];
        UIAction *delete = [UIAction actionWithTitle:ZSIPLoc(@"حذف من المحفوظة", @"Delete Saved App")
                                                image:[UIImage systemImageNamed:@"trash"]
                                           identifier:nil
                                              handler:^(__unused UIAction *action) {
            [weakSelf confirmDeleteSavedEntry:entry];
        }];
        delete.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:delete];
    } else if (kind == ZSIPSectionLibraries && !self.librarySelectionMode &&
               indexPath.row < (NSInteger)self.libraries.count) {
        NSDictionary *library = self.libraries[indexPath.row];
        menuTitle = library[@"name"];
        if (![library[@"injected"] boolValue]) {
            [actions addObject:[UIAction actionWithTitle:ZSIPLoc(@"حقن في التطبيق", @"Inject into App")
                                                    image:[UIImage systemImageNamed:@"syringe.fill"]
                                               identifier:nil
                                                  handler:^(__unused UIAction *action) {
                [weakSelf injectExistingLibrary:library];
            }]];
        }
        [actions addObject:[UIAction actionWithTitle:ZSIPLoc(@"استخراج", @"Extract")
                                                image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                           identifier:nil
                                              handler:^(__unused UIAction *action) {
            [weakSelf extractLibrary:library];
        }]];
        UIAction *delete = [UIAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                                image:[UIImage systemImageNamed:@"trash"]
                                           identifier:nil
                                              handler:^(__unused UIAction *action) {
            [weakSelf confirmDeleteLibrary:library];
        }];
        delete.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:delete];
    } else {
        return nil;
    }
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(
                                                        NSArray<UIMenuElement *> *suggestedActions) {
        return [UIMenu menuWithTitle:menuTitle ?: @"" children:actions];
    }];
}


- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    ZSIPSectionKind kind = [self sectionKindAtIndex:indexPath.section];
    if (kind == ZSIPSectionPreview) return 58;
    return UITableViewAutomaticDimension;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.appPath) return;
    if ([self sectionKindAtIndex:indexPath.section] != ZSIPSectionPreview) return;
    cell.alpha = 0;
    [UIView animateWithDuration:0.35 delay:MIN(indexPath.row, 5) * 0.04
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{ cell.alpha = 1; } completion:nil];
}

- (UITableViewCell *)cellWithTitle:(NSString *)title subtitle:(NSString *)subtitle
                              icon:(NSString *)icon accessory:(BOOL)accessory {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.detailTextLabel.text = subtitle;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    if (icon) {
        cell.imageView.image = [UIImage systemImageNamed:icon];
        [ZSTheme styleIconView:cell.imageView color:[ZSTheme colorForKey:icon]];
    }
    cell.accessoryType = accessory ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    cell.selectionStyle = accessory ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return cell;
}

- (NSString *)sizeText:(unsigned long long)size {
    return [NSByteCountFormatter stringFromByteCount:(long long)size
                                          countStyle:NSByteCountFormatterCountStyleFile];
}

- (UITableViewCell *)savedEntryCell:(NSDictionary *)entry {
    NSString *title = [entry[@"displayName"] length] ? entry[@"displayName"]
        : ([entry[@"originalIPAName"] length] ? entry[@"originalIPAName"]
                                              : ZSIPLoc(@"تطبيق معدّل", @"Edited App"));
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    if ([entry[@"bundleID"] length]) [details addObject:entry[@"bundleID"]];
    if ([entry[@"version"] length])
        [details addObject:[NSString stringWithFormat:@"%@ %@",
                            ZSIPLoc(@"الإصدار", @"Version"), entry[@"version"]]];
    if ([entry[@"size"] unsignedLongLongValue])
        [details addObject:[self sizeText:[entry[@"size"] unsignedLongLongValue]]];
    if ([entry[@"updatedAt"] isKindOfClass:NSDate.class]) {
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterMediumStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        [details addObject:[formatter stringFromDate:entry[@"updatedAt"]]];
    }
    if (![entry[@"ipaExists"] boolValue] || [entry[@"needsPackage"] boolValue])
        [details addObject:ZSIPLoc(@"سيُجهَّز عند المشاركة", @"Packaged when shared")];
    UITableViewCell *cell = [self cellWithTitle:title
                                       subtitle:[details componentsJoinedByString:@" · "]
                                           icon:@"shippingbox" accessory:YES];
    if ([entry[@"id"] isEqualToString:self.currentEntryID]) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    ZSIPSectionKind kind = [self sectionKindAtIndex:indexPath.section];
    if (kind == ZSIPSectionSaved) return [self savedEntryCell:self.savedEntries[indexPath.row]];
    if (kind == ZSIPSectionPreview) {
        NSArray *rows = @[
            @[ZSIPLoc(@"تعديل معلومات التطبيق", @"Edit App Info"),
              ZSIPLoc(@"الاسم واسم الحزمة والإصدار ورقم البناء", @"Name, bundle ID, version and build number"),
              @"info.circle.fill"],
            @[ZSIPLoc(@"تغيير صورة التطبيق", @"Change App Icon"),
              ZSIPLoc(@"اختيار صورة جديدة من مكتبة الصور", @"Pick a new icon from your photo library"),
              @"photo.fill"],
            @[ZSIPLoc(@"ملفات IPA", @"IPA Files"),
              ZSIPLoc(@"تصفح كل الملفات وتعديلها، مع بحث ذكي بالعربية داخلها", @"Browse and edit every file, with smart Arabic search inside them"),
              @"folder.fill"],
            @[ZSIPLoc(@"المكتبات والأطر", @"Libraries & Frameworks"),
              ZSIPLoc(@"حقن مكتبات dylib وإدارتها واستخراجها", @"Inject, manage and extract dylib libraries"),
              @"books.vertical.fill"],
            @[ZSIPLoc(@"محرر ديمو", @"Demo Editor"),
              ZSIPLoc(@"حقن محرر ديمو في التطبيق", @"Inject Demo Editor into the app"),
              @"wand.and.stars"],
            @[ZSIPLoc(@"تصدير IPA المعدّل", @"Export Modified IPA"),
              ZSIPLoc(@"مشاركة النسخة المعدّلة لتوقيعها بشهادتك", @"Share the modified copy to sign with your certificate"),
              @"square.and.arrow.up.fill"],
        ];
        NSArray *row = rows[MIN(indexPath.row, (NSInteger)rows.count - 1)];
        UITableViewCell *cell = [self cellWithTitle:row[0] subtitle:row[1]
                                               icon:row[2] accessory:NO];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    if (kind == ZSIPSectionApp) {
        switch (indexPath.row) {
            case 0: {
                UITableViewCell *cell = [self cellWithTitle:self.displayName
                                                   subtitle:self.originalIPAName ?: @""
                                                       icon:nil accessory:NO];
                UIImage *icon = [self currentIcon];
                if (icon) {
                    cell.imageView.image = icon;
                    cell.imageView.layer.cornerRadius = 10;
                    cell.imageView.clipsToBounds = YES;
                }
                return cell;
            }
            case 1: return [self cellWithTitle:ZSIPLoc(@"اسم الحزمة", @"Bundle ID") subtitle:self.info[@"CFBundleIdentifier"] ?: @""
                                          icon:@"barcode" accessory:NO];
            case 2: return [self cellWithTitle:ZSIPLoc(@"الإصدار", @"Version")
                                      subtitle:[NSString stringWithFormat:@"%@ (%@)",
                                                self.info[@"CFBundleShortVersionString"] ?: @"",
                                                self.info[@"CFBundleVersion"] ?: @""]
                                          icon:@"number" accessory:NO];
            case 3: return [self cellWithTitle:ZSIPLoc(@"الملف التنفيذي", @"Executable") subtitle:self.info[@"CFBundleExecutable"] ?: @""
                                          icon:@"terminal" accessory:NO];
            case 4: return [self cellWithTitle:ZSIPLoc(@"أقل إصدار iOS", @"Minimum iOS") subtitle:self.info[@"MinimumOSVersion"] ?: @""
                                          icon:@"iphone" accessory:NO];
            default: return [self cellWithTitle:ZSIPLoc(@"اختيار ملف IPA آخر", @"Choose Another IPA") subtitle:nil
                                           icon:@"arrow.triangle.2.circlepath" accessory:YES];
        }
    }
    if (kind == ZSIPSectionEdit) {
        NSArray *rows = @[
            @[ZSIPLoc(@"تعديل اسم التطبيق", @"Edit App Name"), self.displayName, @"textformat"],
            @[ZSIPLoc(@"تعديل اسم الحزمة", @"Edit Bundle ID"), self.info[@"CFBundleIdentifier"] ?: @"", @"barcode"],
            @[ZSIPLoc(@"تعديل الإصدار", @"Edit Version"), self.info[@"CFBundleShortVersionString"] ?: @"", @"number"],
            @[ZSIPLoc(@"تعديل رقم البناء", @"Edit Build Number"), self.info[@"CFBundleVersion"] ?: @"", @"hammer"],
            @[ZSIPLoc(@"ملفات IPA", @"IPA Files"), ZSIPLoc(@"تصفح وتعديل وتصدير وحذف وإعادة تسمية", @"Browse, edit, export, delete, rename"), @"folder.fill"],
            @[ZSIPLoc(@"تغيير صورة التطبيق", @"Change App Icon"), ZSIPLoc(@"اختيار صورة من المكتبة", @"Choose a photo"), @"photo"],
        ];
        NSArray *row = rows[indexPath.row];
        return [self cellWithTitle:row[0] subtitle:row[1] icon:row[2] accessory:YES];
    }
    if (kind == ZSIPSectionLibraries) {
        if (indexPath.row == (NSInteger)self.libraries.count) {
            return [self cellWithTitle:ZSIPLoc(@"حقن مكتبة dylib", @"Inject dylib") subtitle:ZSIPLoc(@"اختيار ملف dylib وحقنه في التطبيق", @"Choose a dylib to inject into the app")
                                  icon:@"syringe.fill" accessory:YES];
        }
        if (indexPath.row == (NSInteger)self.libraries.count + 1) {
            UITableViewCell *cell = [self cellWithTitle:ZSIPLoc(@"محرر ديمو", @"Demo Editor")
                subtitle:ZSIPLoc(@"حقن محرر ديمو في التطبيق", @"Inject Demo Editor into the app")
                icon:nil accessory:YES];
            cell.imageView.image = ZSIPDemoEditorIcon();
            cell.imageView.layer.cornerRadius = 22;
            cell.imageView.clipsToBounds = YES;
            return cell;
        }
        NSDictionary *library = self.libraries[indexPath.row];
        NSString *subtitle = [NSString stringWithFormat:@"%@ · %@",
                              [library[@"framework"] boolValue] ? ZSIPLoc(@"إطار", @"Framework") : ZSIPLoc(@"مكتبة", @"Library"),
                              [self sizeText:[library[@"size"] unsignedLongLongValue]]];
        if ([library[@"injected"] boolValue]) subtitle = [subtitle stringByAppendingString:ZSIPLoc(@" · محقونة", @" · Injected")];
        UITableViewCell *cell = [self cellWithTitle:library[@"name"] subtitle:subtitle
                              icon:[library[@"framework"] boolValue] ? @"cube.box" : @"books.vertical"
                         accessory:YES];
        if (self.librarySelectionMode)
            cell.accessoryType = [self.selectedLibraryPaths containsObject:library[@"path"]]
                ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }
    return [self cellWithTitle:ZSIPLoc(@"تصدير IPA المعدّل", @"Export Modified IPA")
                      subtitle:ZSIPLoc(@"توقيع ad-hoc ثم مشاركة الملف لتوقيعه بشهادتك", @"Ad-hoc sign, then share the file to re-sign with your certificate")
                          icon:@"square.and.arrow.up" accessory:YES];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    ZSIPSectionKind kind = [self sectionKindAtIndex:indexPath.section];
    if (kind == ZSIPSectionPreview) { [self pickIPA]; return; }
    if (kind == ZSIPSectionSaved) {
        [self savedEntryActions:self.savedEntries[indexPath.row]];
        return;
    }
    if (kind == ZSIPSectionApp && indexPath.row == 5) [self pickIPA];
    else if (kind == ZSIPSectionEdit) {
        switch (indexPath.row) {
            case 0: [self editField:ZSIPLoc(@"اسم التطبيق", @"App Name") value:self.displayName key:@"name"]; break;
            case 1: [self editField:ZSIPLoc(@"اسم الحزمة", @"Bundle ID") value:self.info[@"CFBundleIdentifier"] key:@"bundle"]; break;
            case 2: [self editField:ZSIPLoc(@"الإصدار", @"Version") value:self.info[@"CFBundleShortVersionString"] key:@"version"]; break;
            case 3: [self editField:ZSIPLoc(@"رقم البناء", @"Build Number") value:self.info[@"CFBundleVersion"] key:@"build"]; break;
            case 4: [self openIPAFiles]; break;
            case 5: [self pickIcon]; break;
        }
    } else if (kind == ZSIPSectionLibraries) {
        if (self.librarySelectionMode) {
            if (indexPath.row < (NSInteger)self.libraries.count) {
                NSString *path = self.libraries[indexPath.row][@"path"];
                if ([self.selectedLibraryPaths containsObject:path])
                    [self.selectedLibraryPaths removeObject:path];
                else
                    [self.selectedLibraryPaths addObject:path];
                [self updateLibrarySelectionActions];
                [tableView reloadRowsAtIndexPaths:@[indexPath]
                                  withRowAnimation:UITableViewRowAnimationNone];
            }
        } else if (indexPath.row == (NSInteger)self.libraries.count) [self pickDylib];
        else if (indexPath.row == (NSInteger)self.libraries.count + 1) [self injectDemoEditor];
        else [self libraryActions:self.libraries[indexPath.row]];
    } else if (kind == ZSIPSectionExport) {
        [self exportIPA];
    }
}

#pragma mark - Picking IPA / dylib

- (void)pickIPA {
    self.pickerMode = ZSIPPickerIPA;
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *ipaType = [UTType typeWithIdentifier:@"com.apple.itunes.ipa"];
    if (ipaType) [types addObject:ipaType];
    [types addObject:UTTypeZIP];
    [types addObject:UTTypeData];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)pickDylib {
    self.pickerMode = ZSIPPickerDylib;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    if (self.pickerMode == ZSIPPickerIPA) [self loadIPA:url];
    else [self injectDylib:url];
}

- (BOOL)findAppInExtracted:(NSString *)extracted
                   appPath:(NSString **)appPath
                      info:(NSMutableDictionary **)info
                     error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *payload = [extracted stringByAppendingPathComponent:@"Payload"];
    for (NSString *item in [fm contentsOfDirectoryAtPath:payload error:nil]) {
        if (![item hasSuffix:@".app"]) continue;
        NSString *candidate = [payload stringByAppendingPathComponent:item];
        NSData *plistData = [NSData dataWithContentsOfFile:
                             [candidate stringByAppendingPathComponent:@"Info.plist"]];
        id plist = plistData ? [NSPropertyListSerialization propertyListWithData:plistData
                                                                         options:NSPropertyListMutableContainersAndLeaves
                                                                          format:nil error:nil] : nil;
        if ([plist isKindOfClass:NSDictionary.class]) {
            if (appPath) *appPath = candidate;
            if (info) *info = plist;
            return YES;
        }
    }
    return ZSIPFail(error, ZSIPLoc(@"لم يتم العثور على تطبيق داخل ملف IPA", @"No app was found inside the IPA file"));
}

- (void)loadIPA:(NSURL *)url {
    NSString *name = url.lastPathComponent;
    NSString *entryID = NSUUID.UUID.UUIDString;
    NSString *work = [self entryDirectoryForID:entryID];
    NSString *extracted = [work stringByAppendingPathComponent:@"extracted"];
    NSString *previousEntryID = self.currentEntryID;
    __block NSString *foundApp = nil;
    __block NSMutableDictionary *foundInfo = nil;
    [self runBusy:ZSIPLoc(@"جارٍ فتح IPA", @"Opening IPA…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil];
        ZSIPProgressBlock extractProgress = ^(double fraction, unsigned long long done,
                                              unsigned long long total) {
            if (progress) progress(fraction >= 0 ? fraction * 0.98 : -1, done, total);
        };
        BOOL ok = ZSIPExtractIPA(url.path, extracted, error, extractProgress) &&
                  [self findAppInExtracted:extracted appPath:&foundApp info:&foundInfo error:error];
        if (!ok) {
            [fm removeItemAtPath:work error:nil];
            return NO;
        }
        if (progress) progress(1.0, 0, 0);
        return YES;
    } done:^{
        [self discardUnmodifiedEntry:previousEntryID];
        self.workRoot = work;
        self.appPath = foundApp;
        self.info = foundInfo;
        self.originalIPAName = name;
        self.currentEntryID = entryID;
        self.currentModified = NO;
        self.currentNeedsPackage = YES;
        [self writeMetaForCurrentEntry:nil];
    }];
}

// Reopen a saved edited app from its extracted tree (no re-import), or
// from its saved .ipa when the tree is gone.
- (void)openSavedEntry:(NSDictionary *)entry shareAfter:(BOOL)shareAfter {
    NSString *entryID = entry[@"id"];
    if ([entryID isEqualToString:self.currentEntryID] && self.appPath) {
        if (shareAfter) [self exportIPA];
        return;
    }
    NSString *work = [self entryDirectoryForID:entryID];
    NSString *extracted = [work stringByAppendingPathComponent:@"extracted"];
    NSString *savedIPA = [self savedIPAPathForEntry:entry];
    NSString *previousEntryID = self.currentEntryID;
    __block NSString *foundApp = nil;
    __block NSMutableDictionary *foundInfo = nil;
    [self runBusy:ZSIPLoc(@"جارٍ فتح التطبيق المحفوظ", @"Opening saved app…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:[extracted stringByAppendingPathComponent:@"Payload"]]) {
            if (!savedIPA || ![fm fileExistsAtPath:savedIPA])
                return ZSIPFail(error, ZSIPLoc(@"ملف التطبيق المحفوظ غير موجود", @"The saved app file is missing"));
            ZSIPProgressBlock extractProgress = ^(double fraction, unsigned long long done,
                                                  unsigned long long total) {
                if (progress) progress(fraction >= 0 ? fraction * 0.98 : -1, done, total);
            };
            if (!ZSIPExtractIPA(savedIPA, extracted, error, extractProgress)) return NO;
        }
        if (![self findAppInExtracted:extracted appPath:&foundApp info:&foundInfo error:error])
            return NO;
        if (progress) progress(1.0, 0, 0);
        return YES;
    } done:^{
        [self discardUnmodifiedEntry:previousEntryID];
        self.workRoot = work;
        self.appPath = foundApp;
        self.info = foundInfo;
        self.originalIPAName = entry[@"originalIPAName"];
        self.currentEntryID = entryID;
        self.currentModified = [entry[@"modified"] boolValue];
        // The saved .ipa contains every auto-saved change only when no
        // later edit failed to package; that state is persisted in the
        // marker/meta, so a stale .ipa is repackaged (or errors) here
        // instead of being shared as the latest edit.
        self.currentNeedsPackage = [entry[@"needsPackage"] boolValue] ||
            [self entryDirectoryNeedsPackage:work meta:entry ipaPath:savedIPA] ||
            !(savedIPA && [NSFileManager.defaultManager fileExistsAtPath:savedIPA]);
        if (shareAfter) [self exportIPA];
    }];
}

// Share a saved entry. Direct sharing is only for a saved .ipa known to
// contain every edit; a stale one (a later edit failed to package) goes
// through open+export, which repackages first and surfaces an error
// rather than silently sending the previous version.
- (void)shareSavedEntry:(NSDictionary *)entry {
    NSString *savedIPA = [self savedIPAPathForEntry:entry];
    BOOL isCurrent = [entry[@"id"] isEqualToString:self.currentEntryID];
    BOOL needsPackage = [entry[@"needsPackage"] boolValue] ||
        [self entryDirectoryNeedsPackage:[self entryDirectoryForID:entry[@"id"]]
                                    meta:entry ipaPath:savedIPA];
    if (!isCurrent && !needsPackage && savedIPA &&
        [NSFileManager.defaultManager fileExistsAtPath:savedIPA]) {
        [self shareFile:savedIPA];
    } else {
        [self openSavedEntry:entry shareAfter:YES];
    }
}

- (void)savedEntryActions:(NSDictionary *)entry {
    NSString *title = [entry[@"displayName"] length] ? entry[@"displayName"]
        : entry[@"originalIPAName"];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
                                                                     message:nil
                                                              preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"فتح وتعديل", @"Open & Edit")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [self openSavedEntry:entry shareAfter:NO];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"مشاركة IPA المعدّل", @"Share Modified IPA")
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [self shareSavedEntry:entry];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف من المحفوظة", @"Delete Saved App")
                                               style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
        [self confirmDeleteSavedEntry:entry];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                               style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)confirmDeleteSavedEntry:(NSDictionary *)entry {
    NSString *title = [entry[@"displayName"] length] ? entry[@"displayName"]
        : entry[@"originalIPAName"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:ZSIPLoc(@"حذف التطبيق المحفوظ؟", @"Delete Saved App?")
                         message:[NSString stringWithFormat:
                                  ZSIPLoc(@"سيتم حذف %@ وملف IPA المعدّل المحفوظ داخل التطبيق نهائياً",
                                          @"%@ and its saved modified IPA will be permanently deleted from the app"),
                                  title ?: @""]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                               style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                               style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
        NSString *entryID = entry[@"id"];
        [NSFileManager.defaultManager removeItemAtPath:[self entryDirectoryForID:entryID]
                                                 error:nil];
        if ([entryID isEqualToString:self.currentEntryID]) {
            self.workRoot = nil;
            self.appPath = nil;
            self.info = nil;
            self.originalIPAName = nil;
            self.currentEntryID = nil;
            self.currentModified = NO;
            self.currentNeedsPackage = NO;
        }
        [self reloadLibraries];
        [self reloadSavedEntries];
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)saveInfo:(NSError **)error {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:self.info
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:error];
    if (!data) return NO;
    return [data writeToFile:[self.appPath stringByAppendingPathComponent:@"Info.plist"]
                     options:NSDataWritingAtomic error:error];
}

- (void)editField:(NSString *)title value:(NSString *)value key:(NSString *)key {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:nil
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = value ?: @"";
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        if (![key isEqualToString:@"name"]) field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حفظ", @"Save") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        NSString *newValue = ZSIPTrim(alert.textFields.firstObject.text);
        [weakSelf applyEdit:key value:newValue];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)applyEdit:(NSString *)key value:(NSString *)value {
    if (!value.length) { [self alert:ZSIPLoc(@"قيمة فارغة", @"Empty Value") message:ZSIPLoc(@"أدخل قيمة صالحة", @"Enter a valid value")]; return; }
    if ([key isEqualToString:@"bundle"]) {
        NSRegularExpression *regex = [NSRegularExpression
            regularExpressionWithPattern:@"^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$" options:0 error:nil];
        if (![regex firstMatchInString:value options:0 range:NSMakeRange(0, value.length)]) {
            [self alert:ZSIPLoc(@"اسم حزمة غير صالح", @"Invalid Bundle ID") message:ZSIPLoc(@"مثال: com.example.app", @"Example: com.example.app")];
            return;
        }
    }
    if (([key isEqualToString:@"version"] || [key isEqualToString:@"build"]) &&
        [value rangeOfCharacterFromSet:
         [NSCharacterSet characterSetWithCharactersInString:@"0123456789."].invertedSet].location != NSNotFound) {
        [self alert:ZSIPLoc(@"إصدار غير صالح", @"Invalid Version") message:ZSIPLoc(@"استخدم أرقاماً ونقاطاً فقط، مثال: 1.2.3", @"Use digits and dots only, e.g. 1.2.3")];
        return;
    }
    NSString *oldBundle = self.info[@"CFBundleIdentifier"];
    [self runBusy:ZSIPLoc(@"جارٍ الحفظ", @"Saving…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        [self markCurrentEntryNeedsPackage];
        NSFileManager *fm = NSFileManager.defaultManager;
        if ([key isEqualToString:@"name"]) {
            self.info[@"CFBundleDisplayName"] = value;
            self.info[@"CFBundleName"] = value;
            for (NSString *item in [fm contentsOfDirectoryAtPath:self.appPath error:nil]) {
                if (![item hasSuffix:@".lproj"]) continue;
                NSString *stringsPath = [[self.appPath stringByAppendingPathComponent:item]
                                         stringByAppendingPathComponent:@"InfoPlist.strings"];
                NSData *data = [NSData dataWithContentsOfFile:stringsPath];
                if (!data) continue;
                id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                     options:NSPropertyListMutableContainersAndLeaves
                                                                      format:nil error:nil];
                if (![plist isKindOfClass:NSMutableDictionary.class]) continue;
                plist[@"CFBundleDisplayName"] = value;
                plist[@"CFBundleName"] = value;
                NSData *out = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                           format:NSPropertyListBinaryFormat_v1_0
                                                                          options:0 error:nil];
                [out writeToFile:stringsPath options:NSDataWritingAtomic error:nil];
            }
        } else if ([key isEqualToString:@"bundle"]) {
            self.info[@"CFBundleIdentifier"] = value;
            // Keep nested bundle identifiers under the new prefix.
            if (oldBundle.length) {
                NSDirectoryEnumerator *e = [fm enumeratorAtPath:self.appPath];
                NSString *rel;
                while ((rel = [e nextObject])) {
                    if (![rel.lastPathComponent isEqualToString:@"Info.plist"] ||
                        [rel isEqualToString:@"Info.plist"]) continue;
                    NSString *path = [self.appPath stringByAppendingPathComponent:rel];
                    NSData *data = [NSData dataWithContentsOfFile:path];
                    id plist = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                                 options:NSPropertyListMutableContainersAndLeaves
                                                                                  format:nil error:nil] : nil;
                    if (![plist isKindOfClass:NSMutableDictionary.class]) continue;
                    NSString *nested = plist[@"CFBundleIdentifier"];
                    if ([nested hasPrefix:[oldBundle stringByAppendingString:@"."]]) {
                        plist[@"CFBundleIdentifier"] =
                            [value stringByAppendingString:[nested substringFromIndex:oldBundle.length]];
                        NSData *out = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                                  options:0 error:nil];
                        [out writeToFile:path options:NSDataWritingAtomic error:nil];
                    }
                }
            }
        } else if ([key isEqualToString:@"version"]) {
            self.info[@"CFBundleShortVersionString"] = value;
        } else if ([key isEqualToString:@"build"]) {
            self.info[@"CFBundleVersion"] = value;
        }
        if (![self saveInfo:error]) return NO;
        [self autoSaveWithProgress:progress];
        return YES;
    } done:nil];
}

- (void)openIPAFiles {
    if (!self.workRoot || !self.appPath) return;
    NSString *extracted = [self.workRoot stringByAppendingPathComponent:@"extracted"];
    if (![NSFileManager.defaultManager fileExistsAtPath:extracted]) {
        [self alert:ZSIPLoc(@"ملفات IPA", @"IPA Files")
              message:ZSIPLoc(@"افتح ملف IPA أولاً", @"Open an IPA file first")];
        return;
    }
    ZSIPFBState *state = [ZSIPFBState new];
    state.rootPath = extracted;
    state.trashPath = [self.workRoot stringByAppendingPathComponent:@".fb-trash"];
    state.clipboard = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    state.onChanged = ^{
        // Mark immediately so export can never share a stale saved IPA;
        // packaging itself runs when returning to IPA Tools.
        weakSelf.fileBrowserDirty = YES;
        [weakSelf markCurrentEntryNeedsPackage];
    };
    ZSIPFileBrowserVC *browser = [[ZSIPFileBrowserVC alloc] initWithState:state
                                                                     path:extracted];
    [self.navigationController pushViewController:browser animated:YES];
}

#pragma mark - Icon

- (void)pickIcon {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = [PHPickerFilter imagesFilter];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;
    [self showBusy:ZSIPLoc(@"جارٍ تغيير الصورة", @"Changing icon…")];
    [result.itemProvider loadObjectOfClass:UIImage.class
                         completionHandler:^(id<NSItemProviderReading> object, NSError *loadError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideBusy];
            if (![object isKindOfClass:UIImage.class]) {
                [self alert:ZSIPLoc(@"تعذرت قراءة الصورة", @"Could Not Read Image") message:loadError.localizedDescription ?: @""];
                return;
            }
            [self applyIcon:(UIImage *)object];
        });
    }];
}

- (NSData *)pngDataForImage:(UIImage *)image size:(CGFloat)size {
    CGSize target = CGSizeMake(size, size);
    // The default renderer format uses the screen scale, which doubled (or
    // tripled) every icon's pixel size. Icons are specified in pixels, so
    // render at scale 1 and opaque (app icons must not carry alpha).
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGFloat scale = MAX(size / image.size.width, size / image.size.height);
        CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((size - drawn.width) / 2, (size - drawn.height) / 2,
                                     drawn.width, drawn.height)];
    }];
    return UIImagePNGRepresentation(rendered);
}

- (void)applyIcon:(UIImage *)image {
    NSDictionary<NSString *, NSNumber *> *icons = @{
        @"AppIcon60x60@2x.png": @120,
        @"AppIcon60x60@3x.png": @180,
        @"AppIcon76x76@2x~ipad.png": @152,
        @"AppIcon83.5x83.5@2x~ipad.png": @167,
        @"AppIcon1024x1024.png": @1024,
    };
    [self runBusy:ZSIPLoc(@"جارٍ تغيير الصورة", @"Changing icon…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        [self markCurrentEntryNeedsPackage];
        for (NSString *name in icons) {
            NSData *data = [self pngDataForImage:image size:icons[name].doubleValue];
            if (!data || ![data writeToFile:[self.appPath stringByAppendingPathComponent:name]
                                    options:NSDataWritingAtomic error:error]) return NO;
        }
        // Remove stale loose AppIcon files so iOS cannot fall back to an
        // old icon size/name left over from the original app.
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *item in [fm contentsOfDirectoryAtPath:self.appPath error:nil]) {
            if ([item hasPrefix:@"AppIcon"] &&
                [item.pathExtension.lowercaseString isEqualToString:@"png"] &&
                !icons[item])
                [fm removeItemAtPath:[self.appPath stringByAppendingPathComponent:item] error:nil];
        }
        NSMutableDictionary *bundleIcons = [self.info[@"CFBundleIcons"] mutableCopy] ?: [NSMutableDictionary dictionary];
        bundleIcons[@"CFBundlePrimaryIcon"] = @{
            @"CFBundleIconFiles": @[@"AppIcon60x60", @"AppIcon76x76", @"AppIcon83.5x83.5"],
            @"UIPrerenderedIcon": @NO,
        };
        self.info[@"CFBundleIcons"] = bundleIcons;
        NSMutableDictionary *ipadIcons = [self.info[@"CFBundleIcons~ipad"] mutableCopy] ?: [NSMutableDictionary dictionary];
        ipadIcons[@"CFBundlePrimaryIcon"] = bundleIcons[@"CFBundlePrimaryIcon"];
        self.info[@"CFBundleIcons~ipad"] = ipadIcons;
        [self.info removeObjectForKey:@"CFBundleIconName"];
        if (![self saveInfo:error]) return NO;
        [self autoSaveWithProgress:progress];
        return YES;
    } done:^{
        [self alert:ZSIPLoc(@"تم تغيير الصورة", @"Icon Changed") message:ZSIPLoc(@"ستظهر الصورة الجديدة بعد تصدير IPA وتثبيته", @"The new icon will appear after exporting and installing the IPA")];
    }];
}

#pragma mark - Inject / extract / delete

- (void)injectDemoEditor {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"DemoEditor" withExtension:@"dylib"];
    if (!url) {
        [self alert:ZSIPLoc(@"تعذر حقن محرر ديمو", @"Could Not Inject Demo Editor")
              message:ZSIPLoc(@"ملف محرر ديمو غير موجود داخل Demo Studio", @"The Demo Editor file is missing inside Demo Studio")];
        return;
    }
    [self injectDylib:url demoEditor:YES];
}

- (void)injectDylib:(NSURL *)url {
    [self injectDylib:url demoEditor:NO];
}

- (void)injectDylib:(NSURL *)url demoEditor:(BOOL)demoEditor {
    NSString *name = url.lastPathComponent;
    if (![name hasSuffix:@".dylib"]) name = [name stringByAppendingPathExtension:@"dylib"];
    NSString *frameworks = [self.appPath stringByAppendingPathComponent:@"Frameworks"];
    NSString *destination = [frameworks stringByAppendingPathComponent:name];
    NSString *executable = self.executablePath;
    [self runBusy:demoEditor ? ZSIPLoc(@"جارٍ حقن محرر ديمو", @"Injecting Demo Editor…")
                             : ZSIPLoc(@"جارٍ حقن المكتبة", @"Injecting library…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        NSData *data = [NSData dataWithContentsOfFile:url.path];
        if (!data) return ZSIPFail(error, ZSIPLoc(@"تعذر قراءة ملف dylib", @"Could not read the dylib file"));
        NSMutableArray<NSValue *> *slices = [NSMutableArray array];
        if (!ZSIPParseSlices(data, slices, error)) return NO;
        BOOL valid = NO;
        for (NSValue *value in slices) {
            ZSIPSlice slice;
            [value getValue:&slice];
            NSData *sliceData = [data subdataWithRange:NSMakeRange(slice.offset, slice.size)];
            uint32_t filetype = 0;
            if (ZSIPIsARM64Slice(sliceData, &filetype) && filetype == MH_DYLIB) valid = YES;
        }
        if (!valid) return ZSIPFail(error, ZSIPLoc(@"الملف المختار ليس مكتبة dylib ‏arm64 صالحة", @"The selected file is not a valid arm64 dylib"));
        if (demoEditor) {
            // The injected menu reads this key, so it follows the
            // language selected in Studio at injection time.
            NSMutableDictionary *info = [self.info mutableCopy] ?: [NSMutableDictionary dictionary];
            info[@"DemoEditorLanguage"] = ZSIPEnglish() ? @"en" : @"ar";
            NSData *plist = [NSPropertyListSerialization dataWithPropertyList:info
                format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
            if (!plist) return NO;
            NSString *infoPath = [self.appPath stringByAppendingPathComponent:@"Info.plist"];
            if (![plist writeToFile:infoPath options:NSDataWritingAtomic error:error]) return NO;
            self.info = info;
        }
        [self markCurrentEntryNeedsPackage];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm createDirectoryAtPath:frameworks withIntermediateDirectories:YES attributes:nil error:error])
            return NO;
        [fm removeItemAtPath:destination error:nil];
        if (![data writeToFile:destination options:NSDataWritingAtomic error:error]) return NO;
        chmod(destination.fileSystemRepresentation, 0755);
        if (!ZSIPAdHocSignFile(destination, name, nil, nil, error)) return NO;
        NSString *loadName = [@"@executable_path/Frameworks" stringByAppendingPathComponent:name];
        BOOL transformed = ZSIPTransformMachO(executable, ^BOOL(NSMutableData *slice, NSError **sliceError) {
            ZSIPRemoveDuplicateRPaths(slice);
            if (!ZSIPAddLoadCommand(slice, LC_RPATH, @"@executable_path/Frameworks", sliceError)) {
                // Header may be full; the absolute @executable_path load
                // command does not strictly need an rpath.
                *sliceError = nil;
            }
            if (!ZSIPAddLoadCommand(slice, LC_LOAD_DYLIB, loadName, sliceError)) return NO;
            return ZSIPAdHocSignSlice(slice, self.info[@"CFBundleIdentifier"] ?: @"app",
                                      nil, nil, sliceError);
        }, error);
        if (!transformed) return NO;
        [self autoSaveWithProgress:progress];
        return YES;
    } done:^{
        if (demoEditor)
            [self alert:ZSIPLoc(@"تم حقن محرر ديمو", @"Demo Editor Injected")
                  message:ZSIPLoc(@"محرر ديمو", @"Demo Editor")];
        else
            [self alert:ZSIPLoc(@"تم حقن المكتبة", @"Library Injected") message:name];
    }];
}

- (void)injectExistingLibrary:(NSDictionary *)library {
    NSString *name = library[@"name"];
    // Use the library's real location inside the app. A library sitting in
    // the app root was previously injected as
    // "@executable_path/Frameworks/<name>", a path that does not exist, so
    // dyld failed to launch the exported app.
    NSString *binaryPath = library[@"binaryPath"];
    NSString *relativeBinary = nil;
    if ([binaryPath hasPrefix:[self.appPath stringByAppendingString:@"/"]])
        relativeBinary = [binaryPath substringFromIndex:self.appPath.length + 1];
    if (!relativeBinary.length ||
        ![NSFileManager.defaultManager fileExistsAtPath:binaryPath]) {
        [self alert:ZSIPLoc(@"تعذر حقن المكتبة", @"Could Not Inject Library")
              message:[NSString stringWithFormat:
                       ZSIPLoc(@"ملف %@ التنفيذي غير موجود داخل التطبيق، لذلك لن تتم إضافة أمر تحميل لمسار غير حقيقي",
                               @"The executable for %@ is missing inside the app, so no load command was added for a non-existent path"),
                       name]];
        return;
    }
    NSString *loadName = [@"@executable_path" stringByAppendingPathComponent:relativeBinary];
    NSString *executable = self.executablePath;
    [self runBusy:ZSIPLoc(@"جارٍ حقن المكتبة", @"Injecting library…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        [self markCurrentEntryNeedsPackage];
        BOOL transformed = ZSIPTransformMachO(executable, ^BOOL(NSMutableData *slice, NSError **sliceError) {
            ZSIPRemoveDuplicateRPaths(slice);
            if (!ZSIPAddLoadCommand(slice, LC_RPATH, @"@executable_path/Frameworks", sliceError)) {
                *sliceError = nil;
            }
            if (!ZSIPAddLoadCommand(slice, LC_LOAD_DYLIB, loadName, sliceError)) return NO;
            return ZSIPAdHocSignSlice(slice, self.info[@"CFBundleIdentifier"] ?: @"app",
                                      nil, nil, sliceError);
        }, error);
        if (!transformed) return NO;
        [self autoSaveWithProgress:progress];
        return YES;
    } done:^{
        [self alert:ZSIPLoc(@"تم حقن المكتبة", @"Library Injected") message:name];
    }];
}

- (void)shareFile:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)libraryActions:(NSDictionary *)library {
    NSString *name = library[@"name"];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
                                                                     message:nil
                                                              preferredStyle:UIAlertControllerStyleActionSheet];
    if (![library[@"injected"] boolValue]) {
        [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حقن في التطبيق", @"Inject into App")
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(UIAlertAction *action) {
            [self injectExistingLibrary:library];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"استخراج", @"Extract") style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [self extractLibrary:library];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete") style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
        [self confirmDeleteLibrary:library];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)extractLibrary:(NSDictionary *)library {
    NSString *source = library[@"path"];
    NSString *name = library[@"name"];
    __block NSString *output = nil;
    [self runBusy:ZSIPLoc(@"جارٍ الاستخراج", @"Extracting…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        NSString *dir = [[ZSIPDocs() stringByAppendingPathComponent:@"IPATools"]
                         stringByAppendingPathComponent:@"Exports"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES attributes:nil error:nil];
        if ([library[@"framework"] boolValue]) {
            output = [dir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"zip"]];
            return ZSIPWriteIPA(source, output, error, progress);
        }
        output = [dir stringByAppendingPathComponent:name];
        [NSFileManager.defaultManager removeItemAtPath:output error:nil];
        return [NSFileManager.defaultManager copyItemAtPath:source toPath:output error:error];
    } done:^{
        [self shareFile:output];
    }];
}

// References that make deletion unsafe: anything outside the main
// executable that strongly loads the library (its load command would
// dangle and dyld would kill the app at launch), plus re-export/upward
// loads anywhere. Weak loads are tolerated by dyld when missing, and the
// main executable's own commands can be removed exactly.
- (NSArray<NSDictionary *> *)blockingReferences:(NSArray<NSDictionary *> *)references {
    return [self blockingReferences:references excludingBinaries:[NSSet set]];
}

// References from binaries that are themselves being deleted in the same
// batch do not block: both files go away together, so nothing dangles.
- (NSArray<NSDictionary *> *)blockingReferences:(NSArray<NSDictionary *> *)references
                            excludingBinaries:(NSSet<NSString *> *)excludedBinaries {
    NSString *executableName = self.info[@"CFBundleExecutable"] ?: @"";
    NSMutableArray<NSDictionary *> *blocking = [NSMutableArray array];
    for (NSDictionary *reference in references) {
        if ([excludedBinaries containsObject:reference[@"binary"]]) continue;
        uint32_t cmd = [reference[@"cmd"] unsignedIntValue];
        BOOL fromMain = [reference[@"binary"] isEqualToString:executableName];
        if (cmd == LC_REEXPORT_DYLIB || cmd == LC_LOAD_UPWARD_DYLIB ||
            (!fromMain && cmd != LC_LOAD_WEAK_DYLIB))
            [blocking addObject:reference];
    }
    return blocking;
}

- (NSSet<NSString *> *)relativeBinaryPathsForLibraries:(NSArray<NSDictionary *> *)libraries {
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    NSString *prefix = [self.appPath stringByAppendingString:@"/"];
    for (NSDictionary *library in libraries) {
        NSString *binaryPath = library[@"binaryPath"];
        if ([binaryPath hasPrefix:prefix])
            [paths addObject:[binaryPath substringFromIndex:prefix.length]];
    }
    return paths;
}

- (void)confirmDeleteSelectedLibraries {
    [self confirmDeleteLibraries:[self selectedLibraries] deleteAll:NO];
}

- (void)confirmDeleteAllLibraries {
    [self confirmDeleteLibraries:self.libraries ?: @[] deleteAll:YES];
}

- (void)confirmDeleteLibraries:(NSArray<NSDictionary *> *)libraries deleteAll:(BOOL)deleteAll {
    if (!libraries.count || self.busy) return;
    NSString *appPath = self.appPath;
    NSString *executable = self.executablePath;
    NSSet<NSString *> *excluded = [self relativeBinaryPathsForLibraries:libraries];
    __block NSMutableArray<NSDictionary *> *deletable = [NSMutableArray array];
    __block NSMutableArray<NSString *> *blockedNames = [NSMutableArray array];
    [self runBusy:ZSIPLoc(@"جارٍ فحص ارتباطات المكتبات", @"Checking library references…")
             work:^BOOL(NSError **error) {
        for (NSDictionary *library in libraries) {
            NSArray<NSDictionary *> *references =
                ZSIPLibraryReferences(appPath, executable, library[@"binaryPath"]);
            if ([self blockingReferences:references excludingBinaries:excluded].count)
                [blockedNames addObject:library[@"name"]];
            else
                [deletable addObject:library];
        }
        return YES;
    } done:^{
        if (!deletable.count) {
            [self alert:ZSIPLoc(@"لا يمكن حذف هذه المكتبات", @"These Libraries Cannot Be Deleted")
                  message:[NSString stringWithFormat:
                           ZSIPLoc(@"هذه مكتبات أصلية تعتمد عليها ملفات أخرى في التطبيق، وحذفها سيكسر التطبيق المصدَّر عند التشغيل:\n%@",
                                   @"These are original libraries other files in the app depend on; deleting them would break the exported app at launch:\n%@"),
                           [blockedNames componentsJoinedByString:@"\n"]]];
            return;
        }
        NSMutableString *message = [NSMutableString stringWithFormat:
            deleteAll ? ZSIPLoc(@"سيُحذف كل ما يمكن حذفه من المكتبات والأطر (%lu عنصراً) نهائياً.",
                                @"All deletable libraries and frameworks (%lu items) will be deleted permanently.")
                      : ZSIPLoc(@"سيُحذف %lu عنصراً نهائياً.",
                                @"%lu items will be deleted permanently."),
            (unsigned long)deletable.count];
        if (blockedNames.count)
            [message appendFormat:ZSIPLoc(@"\nلن تُحذف هذه المكتبات الأصلية لأن ملفات أخرى تعتمد عليها:\n%@",
                                          @"\nThese original libraries will not be deleted because other files depend on them:\n%@"),
             [blockedNames componentsJoinedByString:@"\n"]];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:ZSIPLoc(@"حذف المكتبات؟", @"Delete Libraries?")
                             message:message
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                                   style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                                   style:UIAlertActionStyleDestructive
                                                 handler:^(UIAlertAction *action) {
            [weakSelf deleteLibraries:deletable];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    }];
}

- (void)deleteLibraries:(NSArray<NSDictionary *> *)libraries {
    NSString *appPath = self.appPath;
    NSString *executable = self.executablePath;
    NSString *executableName = self.info[@"CFBundleExecutable"] ?: @"";
    NSSet<NSString *> *excluded = [self relativeBinaryPathsForLibraries:libraries];
    [self runBusy:ZSIPLoc(@"جارٍ حذف المكتبات", @"Deleting libraries…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        // Re-check at deletion time, exactly like single-library delete.
        NSMutableSet<NSString *> *mainLoadNames = [NSMutableSet set];
        for (NSDictionary *library in libraries) {
            NSArray<NSDictionary *> *references =
                ZSIPLibraryReferences(appPath, executable, library[@"binaryPath"]);
            if ([self blockingReferences:references excludingBinaries:excluded].count) {
                return ZSIPFail(error, [NSString stringWithFormat:
                    ZSIPLoc(@"%@ مكتبة أصلية تعتمد عليها ملفات أخرى في التطبيق، وحذفها سيكسر التطبيق المصدَّر",
                            @"%@ is an original library other files in the app depend on; deleting it would break the exported app"),
                    library[@"name"]]);
            }
            for (NSDictionary *reference in references)
                if ([reference[@"binary"] isEqualToString:executableName])
                    [mainLoadNames addObject:reference[@"name"]];
        }
        [self markCurrentEntryNeedsPackage];
        if (mainLoadNames.count) {
            BOOL transformed = ZSIPTransformMachO(executable,
                ^BOOL(NSMutableData *slice, NSError **sliceError) {
                    ZSIPRemoveLoadCommandsWithNames(slice, mainLoadNames);
                    ZSIPRemoveDuplicateRPaths(slice);
                    return ZSIPAdHocSignSlice(slice,
                        self.info[@"CFBundleIdentifier"] ?: @"app", nil, nil, sliceError);
                }, error);
            if (!transformed) return NO;
        }
        NSMutableArray<NSString *> *failed = [NSMutableArray array];
        for (NSDictionary *library in libraries) {
            NSError *removeError = nil;
            if (![NSFileManager.defaultManager removeItemAtPath:library[@"path"]
                                                          error:&removeError])
                [failed addObject:library[@"name"]];
        }
        [self autoSaveWithProgress:progress];
        if (failed.count) {
            return ZSIPFail(error, [NSString stringWithFormat:
                ZSIPLoc(@"أُزيلت أوامر تحميل هذه المكتبات لكن تعذر حذف ملفاتها؛ ستبقى دون استخدام ولن يتعطل التطبيق:\n%@",
                        @"The load commands for these libraries were removed but their files could not be deleted; they will remain unused and the app will still launch:\n%@"),
                [failed componentsJoinedByString:@"\n"]]);
        }
        return YES;
    } done:^{
        self.librarySelectionMode = NO;
        [self.selectedLibraryPaths removeAllObjects];
        [self updateLibrarySelectionActions];
    }];
}

- (void)confirmDeleteLibrary:(NSDictionary *)library {
    NSString *appPath = self.appPath;
    NSString *executable = self.executablePath;
    NSString *binaryPath = library[@"binaryPath"];
    __block NSArray<NSDictionary *> *references = @[];
    [self runBusy:ZSIPLoc(@"جارٍ فحص ارتباطات المكتبة", @"Checking library references…")
             work:^BOOL(NSError **error) {
        references = ZSIPLibraryReferences(appPath, executable, binaryPath);
        return YES;
    } done:^{
        NSArray<NSDictionary *> *blocking = [self blockingReferences:references];
        if (blocking.count) {
            // Prevent: deleting an original library other binaries load
            // would break the exported app, and their load commands
            // cannot be removed safely from here.
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (NSDictionary *reference in blocking) {
                if (![names containsObject:reference[@"binary"]])
                    [names addObject:reference[@"binary"]];
                if (names.count >= 5) break;
            }
            [self alert:ZSIPLoc(@"لا يمكن حذف هذه المكتبة", @"This Library Cannot Be Deleted")
                  message:[NSString stringWithFormat:
                           ZSIPLoc(@"%@ مكتبة أصلية يعتمد عليها التطبيق، وتحذفها سيكسر التطبيق المصدَّر عند التشغيل. ما زالت ملفات أخرى تحمّلها:\n%@",
                                   @"%@ is an original library the app depends on; deleting it would break the exported app at launch. These files still load it:\n%@"),
                           library[@"name"], [names componentsJoinedByString:@"\n"]]];
            return;
        }
        BOOL loadedByMain = NO;
        BOOL weaklyLoadedElsewhere = NO;
        NSString *executableName = self.info[@"CFBundleExecutable"] ?: @"";
        for (NSDictionary *reference in references) {
            if ([reference[@"binary"] isEqualToString:executableName]) loadedByMain = YES;
            else weaklyLoadedElsewhere = YES;
        }
        NSMutableString *message = [NSMutableString stringWithFormat:
            ZSIPLoc(@"سيتم حذف %@", @"%@ will be deleted"), library[@"name"]];
        if (loadedByMain)
            [message appendString:ZSIPLoc(@" وإزالة أمر تحميلها من الملف التنفيذي الرئيسي حتى لا يتعطل تشغيل التطبيق المصدَّر",
                                           @" and its load command will be removed from the main executable so the exported app still launches")];
        [message appendString:ZSIPLoc(@". إذا كان كود التطبيق يستخدم هذه المكتبة فقد تتوقف بعض الميزات أو يتعطل التطبيق عند استخدامها.",
                                       @". If the app's code uses this library, some features may stop working or crash when used.")];
        if (weaklyLoadedElsewhere)
            [message appendString:ZSIPLoc(@" توجد ملفات أخرى تحمّلها بشكل اختياري (weak) وسيتجاوزها النظام عند غيابها.",
                                           @" Other files load it weakly, which the system tolerates when it is missing.")];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:ZSIPLoc(@"حذف المكتبة؟", @"Delete Library?")
                             message:message
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"إلغاء", @"Cancel")
                                                   style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:ZSIPLoc(@"حذف", @"Delete")
                                                   style:UIAlertActionStyleDestructive
                                                 handler:^(UIAlertAction *action) {
            [self deleteLibrary:library];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    }];
}

- (void)deleteLibrary:(NSDictionary *)library {
    NSString *path = library[@"path"];
    NSString *binaryPath = library[@"binaryPath"];
    NSString *appPath = self.appPath;
    NSString *executable = self.executablePath;
    NSString *executableName = self.info[@"CFBundleExecutable"] ?: @"";
    [self runBusy:ZSIPLoc(@"جارٍ حذف المكتبة", @"Deleting library…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        // Re-check at deletion time; never delete first and discover a
        // dangling reference afterwards.
        NSArray<NSDictionary *> *references =
            ZSIPLibraryReferences(appPath, executable, binaryPath);
        if ([self blockingReferences:references].count) {
            return ZSIPFail(error, ZSIPLoc(@"هذه مكتبة أصلية تعتمد عليها ملفات أخرى في التطبيق، وحذفها سيكسر التطبيق المصدَّر",
                                           @"This is an original library other files in the app depend on; deleting it would break the exported app"));
        }
        [self markCurrentEntryNeedsPackage];
        NSMutableSet<NSString *> *mainLoadNames = [NSMutableSet set];
        for (NSDictionary *reference in references) {
            if ([reference[@"binary"] isEqualToString:executableName])
                [mainLoadNames addObject:reference[@"name"]];
        }
        // Remove the main executable's load commands first: if that
        // fails, the library file is still in place and nothing breaks.
        if (mainLoadNames.count) {
            BOOL transformed = ZSIPTransformMachO(executable,
                ^BOOL(NSMutableData *slice, NSError **sliceError) {
                    ZSIPRemoveLoadCommandsWithNames(slice, mainLoadNames);
                    ZSIPRemoveDuplicateRPaths(slice);
                    return ZSIPAdHocSignSlice(slice,
                        self.info[@"CFBundleIdentifier"] ?: @"app", nil, nil, sliceError);
                }, error);
            if (!transformed) return NO;
        }
        if (![NSFileManager.defaultManager removeItemAtPath:path error:error]) {
            // Load commands are already gone, so the leftover file is
            // simply unused; the exported app still launches.
            return ZSIPFail(error, ZSIPLoc(@"أُزيل أمر تحميل المكتبة لكن تعذر حذف ملفها؛ سيبقى الملف دون استخدام ولن يتعطل التطبيق",
                                           @"The library's load command was removed but its file could not be deleted; the file will remain unused and the app will still launch"));
        }
        [self autoSaveWithProgress:progress];
        return YES;
    } done:nil];
}

#pragma mark - Export

- (BOOL)signBundle:(NSString *)bundlePath error:(NSError **)error {
    NSData *plistData = [NSData dataWithContentsOfFile:
                         [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    id plist = plistData ? [NSPropertyListSerialization propertyListWithData:plistData
                                                                     options:0 format:nil error:nil] : nil;
    if (![plist isKindOfClass:NSDictionary.class]) return YES;
    NSString *executableName = plist[@"CFBundleExecutable"];
    NSString *identifier = plist[@"CFBundleIdentifier"] ?: executableName;
    if (!executableName.length) return YES;
    NSString *executable = [bundlePath stringByAppendingPathComponent:executableName];
    if (![NSFileManager.defaultManager fileExistsAtPath:executable]) return YES;
    if (!ZSIPRegenerateCodeResources(bundlePath, executableName, error)) return NO;
    NSData *resources = [NSData dataWithContentsOfFile:
        [[bundlePath stringByAppendingPathComponent:@"_CodeSignature"]
         stringByAppendingPathComponent:@"CodeResources"]];
    return ZSIPAdHocSignFile(executable, identifier, plistData, resources, error);
}

- (void)exportIPA {
    if (!self.appPath) return;
    // Auto-save keeps the saved .ipa current after every modification, so
    // sharing is immediate unless packaging is still owed.
    NSDictionary *entry = @{@"id": self.currentEntryID ?: @"",
                            @"ipaFileName": [self sanitizedIPAFileName]};
    NSString *savedIPA = [self savedIPAPathForEntry:entry];
    NSString *directory = [self entryDirectoryForID:self.currentEntryID];
    BOOL needsPackage = self.currentNeedsPackage ||
        [self entryDirectoryNeedsPackage:directory
                                    meta:[self metaForEntryDirectory:directory]
                                 ipaPath:savedIPA];
    if (!needsPackage && savedIPA &&
        [NSFileManager.defaultManager fileExistsAtPath:savedIPA]) {
        [self shareFile:savedIPA];
        return;
    }
    // Packaging is owed: if it fails, runBusy shows the error and nothing
    // is shared, so the previous saved version is never sent silently.
    __block NSString *output = nil;
    [self runBusy:ZSIPLoc(@"جارٍ تصدير IPA", @"Exporting IPA…") progress:YES
             work:^BOOL(ZSIPProgressBlock progress, NSError **error) {
        if (![self packageCurrentIPAWithProgress:progress error:error]) return NO;
        output = [self savedIPAPathForEntry:@{@"id": self.currentEntryID ?: @"",
                                              @"ipaFileName": [self sanitizedIPAFileName]}];
        return output != nil;
    } done:^{
        if (output) [self shareFile:output];
    }];
}

@end

UIViewController *TMCIPAToolsRoot(void) {
    return [[ZSIPAToolsViewController alloc] init];
}
