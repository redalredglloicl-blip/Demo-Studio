#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, TMCArchiveErrorCode) {
    TMCArchiveInvalid = 1,
    TMCArchivePassword = 2,
    TMCArchiveCancelled = 3,
    TMCArchiveLimit = 4,
    TMCArchiveProjectInvalid = 5,
};

typedef void (^TMCArchiveProgress)(NSUInteger files, unsigned long long bytes);

// Extracts into a new, private directory. No external commands or code execution.
BOOL TMCExtractArchive(NSURL *input, NSURL *destination, NSString *password,
                       NSProgress *cancellation, TMCArchiveProgress progress, NSError **error);
// Same safe extraction with caller-chosen caps (0 = default cap). Used by
// the Swift SDK ZIP import, whose known size allows much tighter limits
// than a general project archive: expanded bytes, single-file bytes and
// entry count are all enforced while streaming, before disk fills.
BOOL TMCExtractArchiveWithLimits(NSURL *input, NSURL *destination, NSString *password,
                                 NSProgress *cancellation, TMCArchiveProgress progress,
                                 unsigned long long maxExpandedBytes,
                                 unsigned long long maxFileBytes,
                                 NSUInteger maxEntries, NSError **error);
BOOL TMCExtractDebPackage(NSURL *input, NSURL *destination,
                          NSProgress *cancellation, TMCArchiveProgress progress, NSError **error);
NSArray<NSDictionary *> *TMCArchiveProjects(NSString *root, NSProgress *cancellation, NSError **error);
// Preserves an existing manifest; creates one for a plain source/Theos directory.
NSDictionary *TMCPrepareImportedProject(NSString *root, NSString *fallbackName, NSError **error);
