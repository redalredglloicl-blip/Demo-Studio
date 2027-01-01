//
//  DemoEditor.m
//  Demo Studio
//
//  Demo Editor: the complete in-app value editor extracted from the
//  user's ordinary Demo project and integrated into Demo Studio.
//  It is compiled by scripts/build.py into DemoEditor.dylib, bundled
//  in Studio, and injected from IPA Tools into a selected app.
//
//  Features kept from the original editor: exact search (int32,
//  int64, float, double, auto), refine and fuzzy refine, encrypted
//  differential search (fixed XOR / multiply), edit with page
//  protection retry, freeze, saved values with slide-aware
//  re-apply, value watch, pre-edit save backup/restore, live
//  result refresh, draggable floating button, and game-speed
//  clock scaling. It runs inside the injected app process; values
//  controlled by a server cannot be changed locally. No substrate
//  dependency: plain LC_LOAD_DYLIB injection only.
//
//  Compiled WITHOUT ARC (MRC), like the original. Retains and
//  releases below are balanced by hand; process-lifetime statics
//  are intentionally kept.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <mach/mach_time.h> // v2.31: mach_absolute_time + mach_timebase_info live here, NOT in <mach/mach.h> — their absence failed the 2.30 build.
#import <mach-o/dyld.h> // v2.32: _dyld_image_count / slide, for slide-aware saved addresses (feature 6).
#import <mach-o/loader.h> // v2.32: mach_header_64 / LC_SEGMENT_64, same reason.
#import <stdio.h>
#import <unistd.h>
#import <pthread.h>
#import <sys/time.h>
#import <time.h>
// NOTE: <mach/mach_vm.h> is stubbed out in the iOS SDK (its first line is
// `#error mach_vm.h unsupported.`), so declare the one function we need
// ourselves. mach_vm_region lives in libSystem at runtime, so this links.
extern kern_return_t mach_vm_region(vm_map_t target_task,
                                    mach_vm_address_t *address,
                                    mach_vm_size_t *size,
                                    vm_region_flavor_t flavor,
                                    vm_region_info_t info,
                                    mach_msg_type_number_t *infoCnt,
                                    mach_port_t *object_name);
// vm_page_size is the host page size (16K on arm64 iOS); needed
// to round addresses down for vm_protect in writeBits:.
extern vm_size_t vm_page_size;


// Language is chosen in Demo Studio at injection time and stored
// in the injected app's Info.plist as DemoEditorLanguage (ar/en).
// Without it, fall back to the device language; Arabic is default
// unless the device clearly prefers English.
static BOOL DemoEditorEnglish(void) {
	NSString *language = [NSBundle.mainBundle objectForInfoDictionaryKey:@"DemoEditorLanguage"];
	if ([language isEqualToString:@"en"]) return YES;
	if ([language isEqualToString:@"ar"]) return NO;
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"en"];
}
static NSString *DemoLoc(NSString *arabic) {
	if (!DemoEditorEnglish()) return arabic;
	static NSDictionary *map = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		map = [[NSDictionary alloc] initWithObjectsAndKeys:
			@"Invalid number — enter a value that fits the type.", @"الرقم مو صحيح — اكتب رقم يناسب النوع.",
			@"Search is still running — wait for it to finish.", @"البحث شغال بعد — انتظر يخلص.",
			@"Int32", @"صحيح",
			@"Encrypted", @"مشفّر",
			@"Enter the number here", @"اكتب الرقم هنا",
			@"Search", @"بحث",
			@"Enter the number and tap Search.", @"اكتب الرقم ودوس بحث.",
			@"Freeze Value", @"تثبيت القيمة",
			@"Watch Value", @"مراقبة القيمة",
			@"Value: %@", @"القيمة: %@",
			@"Int64", @"كبير",
			@"Float", @"فلوت",
			@"Double", @"دبل",
			@"Auto", @"تلقائي",
			@"Could not save the snapshot — try again.", @"ما قدرت أحفظ اللقطة — جرّب مرة ثانية.",
			@"Take a snapshot first.", @"خذ لقطة أول شي.",
			@"The snapshot is gone — take a new one.", @"اللقطة راحت — خذ لقطة جديدة.",
			@"Refine", @"تضييق",
			@"Save", @"حفظ",
			@"Restore Backup", @"استرجاع النسخة",
			@"?", @"؟",
			@"Results: %lu — tap one to edit it.", @"النتائج: %lu — دوس على وحدة وعدّلها.",
			@"Second value — enter the new number", @"القيمة الثانية — اكتب الرقم الجديد",
			@"Snapshot taken — change the number in the app and tap Find.", @"تم أخذ اللقطة — غيّر الرقم باللعبة ودوس دوّر.",
			@"No results yet — search first.", @"ما عندك نتائج — ابحث أول شي.",
			@"Refining…", @"جاري التضييق…",
			@"Results: %lu — if one value remains, tap it to edit.", @"النتائج: %lu — إذا بقى رقم واحد، دوس عليه وعدّله.",
			@"Unfreeze", @"إلغاء التثبيت",
			@"Stop Watching", @"إيقاف المراقبة",
			@"Value not found — try another type or number.", @"ما لگيت هاي القيمة — جرّب نوع ثاني أو رقم ثاني.",
			@"Too many results (over 100,000) — change the value in the app, then refine.", @"النتائج هواي (فوق 100 ألف) — غيّر القيمة باللعبة وبعدين ضيّق البحث.",
			@"No results remain — start a new search.", @"ما بقى ولا نتيجة — ابدأ بحث جديد.",
			@"Encrypted search needs Int32 or Int64 — change the type.", @"البحث المشفّر يحتاج نوع صحيح أو كبير — بدّل النوع.",
			@"Encrypted search works with Int32 and Int64 only — change the type.", @"البحث المشفّر يشتغل على صحيح وكبير بس — بدّل النوع.",
			@"Could not read the app memory — try again.", @"ما قدرت أقرأ ذاكرة اللعبة — جرّب مرة ثانية.",
			@"The number did not change — change it in the app, then tap Find.", @"ما غيّرت الرقم — غيّر القيمة باللعبة وبعدين دوس دوّر.",
			@"Nothing found — try changing the number more.", @"ما لگينا شي — جرّب غيّر الرقم أكثر.",
			@"Too many results (over 100,000) — change the number more, then find again.", @"النتائج هواي (فوق 100 ألف) — غيّر الرقم أكثر وبعدين دوّر من جديد.",
			@"No save files found to copy — no backup was saved.", @"ما لگيت ملفات حفظ أنسخها — ما انحفظت نسخة.",
			@"Backup saved (%lu files), but truncated — the save is over 200 MB.", @"تم حفظ نسخة احتياطية (%lu ملف)، بس انقطعت — الحفظ أكبر من 200 ميغا.",
			@"App save backed up (%lu files) before editing.", @"تم حفظ نسخة احتياطية من حفظ اللعبة (%lu ملف) قبل التعديل.",
			@"No backup yet — it is saved before the first edit of the session.", @"ما عندك نسخة محفوظة — النسخة تنحفظ قبل أول تعديل بالجلسة.",
			@"The backup is empty — nothing was restored.", @"النسخة فاضية — ما استرجعت شي.",
			@"Backup restored (%lu files) — the app save is back to before the edit.", @"تم استرجاع النسخة (%lu ملف) — حفظ اللعبة رجع مثل ما كان قبل التعديل.",
			@"Demo Editor", @"محرر ديمو",
			@"Close", @"إغلاق",
			@"Changed", @"تغيّر",
			@"Unchanged", @"ما تغيّر",
			@"Increased", @"زاد",
			@"Decreased", @"قلّ",
			@"Saved", @"المحفوظات",
			@"Edit Value", @"تعديل القيمة",
			@"Edit", @"تعديل",
			@"Delete", @"حذف",
			@"Back", @"رجوع",
			@"Applied %lu saved values automatically and skipped %lu (their locations could not be found this launch).", @"تم تطبيق %lu قيمة محفوظة تلقائياً، وتخطّينا %lu (ما نگدر نلگي مكانها بهالتشغيلة).",
			@"Applied %lu saved values automatically.", @"تم تطبيق %lu قيمة محفوظة تلقائياً.",
			@"Saved: %lu values — tap one to edit it.", @"المحفوظات: %lu قيمة محفوظة — دوس على وحدة وعدّلها.",
			@"Nothing saved yet — tap a result, then tap Save.", @"ما عندك شي محفوظ بعد — دوس على نتيجة ودوس حفظ.",
			@"First value — enter the current number", @"القيمة الأولى — اكتب الرقم الحالي",
			@"Snapshot", @"خذ لقطة",
			@"Find", @"دوّر",
			@"Enter the current number and tap Snapshot, then change it in the app.", @"اكتب الرقم الحالي ودوس خذ لقطة، بعدين غيّره باللعبة.",
			@"Taking snapshot…", @"جاري أخذ اللقطة…",
			@"Snapshot taken but truncated (memory over 512 MB) — results may be incomplete. Change the number and tap Find.", @"تم أخذ اللقطة، بس انقطعت (الذاكرة فوق 512 ميغا) — النتائج ممكن تكون ناقصة. غيّر الرقم ودوس دوّر.",
			@"Searching…", @"جاري البحث…",
			@"Results: %lu — change the number in the app, then tap Refine.", @"النتائج: %lu — غيّر الرقم باللعبة وبعدين دوس تضييق.",
			@"Finding…", @"جاري التدوير…",
			@"Frozen • ", @"مثبّت • ",
			@"Enter the new number", @"اكتب الرقم الجديد",
			@"Could not read the value", @"ما گدرت أقرأ القيمة",
			@"Write Value", @"كتابة القيمة",
			@"This value is transformed in a way that cannot be edited — it can only be frozen.", @"هاي القيمة مشفّرة بطريقة ما نگدر نعدّلها — بس نگدر نثبّتها.",
			@"%@ Edited.", @"%@ تم التعديل.",
			@"Edited.", @"تم التعديل.",
			@"Could not edit this value — the app protects this memory.", @"ما قدرت أعدّل هاي القيمة — اللعبة حامية هاي الذاكرة.",
			@"Value frozen — it will stay as it is.", @"القيمة مثبّتة — راح تبقى مثل ما هي.",
			@"Unfrozen.", @"تم إلغاء التثبيت.",
			@"%@ Saved value written.", @"%@ انكتبت القيمة المحفوظة.",
			@"Saved value written.", @"انكتبت القيمة المحفوظة.",
			@"Saved to the saved list.", @"انحفظت بقائمة المحفوظات.",
			@"Watching stopped.", @"تم إيقاف المراقبة.",
			@"Watching the value — it appears at the top and updates every second.", @"جاي أراقب القيمة — تطلع فوك الشاشة وتتحدث كل ثانية.",
			@"Restoring…", @"جاري الاسترجاع…",
			@"Watching…", @"مراقبة…",
			@"Watch: ?", @"المراقبة: ؟",
			@"Value changed: %@ (was %@)", @"تغيّرت القيمة: %@ (كانت %@)", nil];
	});
	return map[arabic] ?: arabic;
}

@class DemoEditorOverlay;

// First scan keeps at most this many addresses. Past it the scan
// stops and the menu says so — refine from a smaller set instead
// of pretending the list is complete.
static const NSUInteger kDemoEditorMaxResults = 100000;
// A scan reads memory in chunks of this size.
static const vm_size_t kDemoEditorChunkSize = 1024 * 1024;
// The freeze thread re-writes frozen addresses this often.
static const NSTimeInterval kDemoEditorFreezeInterval = 0.25;
// NSUserDefaults key (inside the GAME's defaults, so the saved
// list is per game automatically) for the saved values.
static NSString * const kDemoEditorSavedDefaultsKey = @"DemoEditorSaved";
// Encrypted search (v2.27): the snapshot file name inside
// NSTemporaryDirectory(), and the cap on snapshot bytes. Past
// the cap the snapshot stops adding regions and reports the
// truncation honestly instead of pretending it is complete.
static NSString * const kDemoEditorSnapshotFileName = @"DemoEditorSnapshot.bin";
static const uint64_t kDemoEditorSnapshotMaxBytes = 512ULL * 1024ULL * 1024ULL;
// v2.32 feature 8 (save backup): folder inside the game's
// Library/ (NSHomeDirectory()/Library/DemoEditorBackup), with
// Documents/ and Preferences/ mirrored under it. A single file
// over 50MB is skipped, and copying stops past 200MB total.
static NSString * const kDemoEditorBackupDirName = @"DemoEditorBackup";
static const uint64_t kDemoEditorBackupMaxFileBytes = 50ULL * 1024ULL * 1024ULL;
static const uint64_t kDemoEditorBackupMaxTotalBytes = 200ULL * 1024ULL * 1024ULL;
// v2.32 feature 7 (value watch): the on-screen value refreshes
// this often. One vm_read a second — negligible.
static const NSTimeInterval kDemoEditorWatchInterval = 1.0;
// v2.32 feature 10 (live results refresh): the visible rows
// re-read their values this often while the menu is open.
static const NSTimeInterval kDemoEditorLiveRefreshInterval = 2.5;

typedef NS_ENUM(NSInteger, DemoEditorValueType) {
	DemoEditorValueTypeInt32 = 0,
	DemoEditorValueTypeInt64 = 1,
	DemoEditorValueTypeFloat = 2,
	DemoEditorValueTypeDouble = 3,
	// v2.32 feature 9 (auto-detect): search all four types at
	// once and tag each hit with the type that matched. The
	// type picker has "تلقائي" as its 5th segment (index 4),
	// so selectedType maps straight onto this value.
	DemoEditorValueTypeAuto = 4,
};

typedef NS_ENUM(NSInteger, DemoEditorRefineMode) {
	DemoEditorRefineChanged = 0,
	DemoEditorRefineUnchanged = 1,
	DemoEditorRefineIncreased = 2,
	DemoEditorRefineDecreased = 3,
};

// How a found value is stored in the game (v2.27). Plain is the
// old behaviour (bits ARE the displayed value). XOR means the
// game stores (displayed ^ key), Multiply means it stores
// (displayed * K). transformParam holds the key, or K. A
// Multiply hit whose K could not be derived stores param 0
// and is NOT editable — see DemoEditorStoredBitsForDisplayed.
typedef NS_ENUM(NSInteger, DemoEditorValueTransform) {
	DemoEditorValueTransformPlain = 0,
	DemoEditorValueTransformXOR = 1,
	DemoEditorValueTransformMultiply = 2,
};

// MARK: - DemoEditorResult

/// One found address. `bits` holds the raw value bits (4 bytes for
/// int32/float, 8 bytes for int64/double, stored in the low bytes),
/// so one field covers every type.
@interface DemoEditorResult : NSObject
@property (nonatomic, assign) uint64_t address;
@property (nonatomic, assign) uint64_t bits;
@property (nonatomic, assign) DemoEditorValueType type;
@property (nonatomic, assign) BOOL frozen;
@property (nonatomic, copy) NSString *label;
// v2.27: how the value is stored (Plain by default — every
// pre-2.27 result is Plain/0, so old saved lists load unchanged).
@property (nonatomic, assign) DemoEditorValueTransform transform;
@property (nonatomic, assign) uint64_t transformParam;
// v2.32 feature 6 (auto-apply, slide-aware): a saved ABSOLUTE
// address is stale next launch — ASLR moves every image by a
// different slide. So a saved value also records WHERE it lives
// relative to its owning image: relOffset is the address minus
// the image's unslid base minus the slide at save time, and
// imageName is the image's file name. At load the current slide
// is added back (base + current slide + relOffset). relocatable
// is NO for values that live in no image at all (heap values):
// a heap address has no stable base, so it can never be
// re-found next launch — it stays in the list for manual use,
// but auto-apply and the freeze loop never write to it (see
// the explicit relocationKnown && !relocatable skip in both).
// relocationKnown tells a v2.32 save apart from an old one:
// pre-2.32 saves carry NO relocation keys at all, so their
// relocatable reads as NO too — but they are old saves, not
// known heap values, and keep the old behaviour (applied as
// before, absolute address). Only an entry that actually
// carries relocation info AND has relocatable == NO is a
// known heap value and is skipped.
@property (nonatomic, assign) uint64_t relOffset;
@property (nonatomic, copy) NSString *imageName;
@property (nonatomic, assign) int64_t slideAtSave;
@property (nonatomic, assign) BOOL relocatable;
@property (nonatomic, assign) BOOL relocationKnown;
@end

@implementation DemoEditorResult
@end

// MARK: - Value helpers (plain C, no object state)

static size_t DemoEditorSizeForType(DemoEditorValueType type) {
	switch (type) {
		case DemoEditorValueTypeInt32: return 4;
		case DemoEditorValueTypeInt64: return 8;
		case DemoEditorValueTypeFloat: return 4;
		case DemoEditorValueTypeDouble: return 8;
	}
	return 4;
}

static BOOL DemoEditorParseBits(NSString *text, DemoEditorValueType type, uint64_t *bitsOut) {
	if (text == nil || text.length == 0 || bitsOut == NULL) {
		return NO;
	}
	const char *cText = [text UTF8String];
	char *end = NULL;
	switch (type) {
		case DemoEditorValueTypeInt32: {
			long long v = strtoll(cText, &end, 10);
			if (end == cText || v < INT32_MIN || v > INT32_MAX) {
				return NO;
			}
			int32_t i = (int32_t)v;
			*bitsOut = 0;
			memcpy(bitsOut, &i, 4);
			return YES;
		}
		case DemoEditorValueTypeInt64: {
			long long v = strtoll(cText, &end, 10);
			if (end == cText) {
				return NO;
			}
			*bitsOut = (uint64_t)v;
			return YES;
		}
		case DemoEditorValueTypeFloat: {
			float f = strtof(cText, &end);
			if (end == cText) {
				return NO;
			}
			*bitsOut = 0;
			memcpy(bitsOut, &f, 4);
			return YES;
		}
		case DemoEditorValueTypeDouble: {
			double d = strtod(cText, &end);
			if (end == cText) {
				return NO;
			}
			*bitsOut = 0;
			memcpy(&(*bitsOut), &d, 8);
			return YES;
		}
	}
	return NO;
}

static NSString *DemoEditorStringForBits(uint64_t bits, DemoEditorValueType type) {
	switch (type) {
		case DemoEditorValueTypeInt32: {
			int32_t v = 0;
			memcpy(&v, &bits, 4);
			return [NSString stringWithFormat:@"%d", (int)v];
		}
		case DemoEditorValueTypeInt64: {
			return [NSString stringWithFormat:@"%lld", (long long)bits];
		}
		case DemoEditorValueTypeFloat: {
			float f = 0;
			memcpy(&f, &bits, 4);
			return [NSString stringWithFormat:@"%g", (double)f];
		}
		case DemoEditorValueTypeDouble: {
			double d = 0;
			memcpy(&d, &bits, 8);
			return [NSString stringWithFormat:@"%g", d];
		}
	}
	return @"?";
}

/// The short Iraqi name of a value type, for the result rows
/// and the edit panel (v2.28: the subtitle used to be empty for
/// every unfrozen, unlabelled result). Switch, not an array
/// index — a corrupt saved list could hold an out-of-range
/// type and an index would crash the game.
static NSString *DemoEditorTypeName(DemoEditorValueType type) {
	switch (type) {
		case DemoEditorValueTypeInt32: return DemoLoc(@"صحيح");
		case DemoEditorValueTypeInt64: return DemoLoc(@"كبير");
		case DemoEditorValueTypeFloat: return DemoLoc(@"فلوت");
		case DemoEditorValueTypeDouble: return DemoLoc(@"دبل");
		// v2.32 auto: results always carry a concrete type, so
		// this is only reached if Auto itself is ever named.
		case DemoEditorValueTypeAuto: return DemoLoc(@"تلقائي");
	}
	return DemoLoc(@"صحيح");
}

/// Numeric comparison of two values of the same type: -1 / 0 / 1.
/// Used by the fuzzy refine (changed / bigger / smaller).
static int DemoEditorCompareBits(uint64_t a, uint64_t b, DemoEditorValueType type) {
	switch (type) {
		case DemoEditorValueTypeInt32: {
			int32_t x = 0, y = 0;
			memcpy(&x, &a, 4);
			memcpy(&y, &b, 4);
			if (x < y) return -1;
			if (x > y) return 1;
			return 0;
		}
		case DemoEditorValueTypeInt64: {
			int64_t x = (int64_t)a, y = (int64_t)b;
			if (x < y) return -1;
			if (x > y) return 1;
			return 0;
		}
		case DemoEditorValueTypeFloat: {
			float x = 0, y = 0;
			memcpy(&x, &a, 4);
			memcpy(&y, &b, 4);
			if (x < y) return -1;
			if (x > y) return 1;
			return 0;
		}
		case DemoEditorValueTypeDouble: {
			double x = 0, y = 0;
			memcpy(&x, &a, 8);
			memcpy(&y, &b, 8);
			if (x < y) return -1;
			if (x > y) return 1;
			return 0;
		}
	}
	return 0;
}

// MARK: - Encrypted-value transform helpers (v2.27, plain C)
//
// The game shows the player a DISPLAYED value but stores a
// TRANSFORMED one. These two convert between the two, so the
// menu always shows the displayed value and only ever writes
// stored bits. Plain is the identity. Float/double have no
// transform (encrypted search is integers only), so they also
// pass through unchanged here.
static uint64_t DemoEditorMaskForType(DemoEditorValueType type) {
	size_t size = DemoEditorSizeForType(type);
	return (size == 8) ? UINT64_MAX : ((1ULL << (size * 8)) - 1);
}

// Displayed -> stored. Returns NO when the conversion is
// impossible: Multiply with param 0, i.e. a multiply hit whose
// K could not be derived (sA did not divide evenly by A).
// The caller must NOT write in that case.
static BOOL DemoEditorStoredBitsForDisplayed(uint64_t displayed, DemoEditorValueTransform transform, uint64_t param, DemoEditorValueType type, uint64_t *storedOut) {
	if (storedOut == NULL) {
		return NO;
	}
	uint64_t mask = DemoEditorMaskForType(type);
	switch (transform) {
		case DemoEditorValueTransformPlain:
			*storedOut = displayed & mask;
			return YES;
		case DemoEditorValueTransformXOR:
			*storedOut = (displayed ^ param) & mask;
			return YES;
		case DemoEditorValueTransformMultiply: {
			if (param == 0) {
				return NO;
			}
			if (type == DemoEditorValueTypeInt32) {
				int32_t d = 0, k = 0;
				uint64_t dp = displayed & mask, kp = param & mask;
				memcpy(&d, &dp, 4);
				memcpy(&k, &kp, 4);
				int32_t r = (int32_t)((__int128)d * (__int128)k);
				*storedOut = 0;
				memcpy(storedOut, &r, 4);
				return YES;
			}
			if (type == DemoEditorValueTypeInt64) {
				int64_t d = (int64_t)displayed;
				int64_t k = (int64_t)param;
				int64_t r = (int64_t)((__int128)d * (__int128)k);
				*storedOut = (uint64_t)r;
				return YES;
			}
			*storedOut = displayed & mask;
			return YES;
		}
	}
	*storedOut = displayed & mask;
	return YES;
}

// Stored -> displayed (the inverse, for showing values).
// Multiply: stored / param when it divides evenly; otherwise
// the stored bits as-is (the displayed value is not derivable,
// but showing the stored bits beats showing nothing — and the
// edit path above refuses to write for that case anyway).
static uint64_t DemoEditorDisplayedBitsForStored(uint64_t stored, DemoEditorValueTransform transform, uint64_t param, DemoEditorValueType type) {
	uint64_t mask = DemoEditorMaskForType(type);
	switch (transform) {
		case DemoEditorValueTransformPlain:
			return stored & mask;
		case DemoEditorValueTransformXOR:
			return (stored ^ param) & mask;
		case DemoEditorValueTransformMultiply: {
			if (param == 0) {
				return stored & mask;
			}
			if (type == DemoEditorValueTypeInt32) {
				int32_t s = 0, k = 0;
				uint64_t sp = stored & mask, kp = param & mask;
				memcpy(&s, &sp, 4);
				memcpy(&k, &kp, 4);
				if (k == 0 || (k == -1 && s == INT32_MIN) || (s % k) != 0) {
					return stored & mask;
				}
				int32_t r = (int32_t)(s / k);
				uint64_t out = 0;
				memcpy(&out, &r, 4);
				return out;
			}
			if (type == DemoEditorValueTypeInt64) {
				int64_t s = (int64_t)stored;
				int64_t k = (int64_t)param;
				if (k == 0 || (k == -1 && s == INT64_MIN) || (s % k) != 0) {
					return stored & mask;
				}
				return (uint64_t)(s / k);
			}
			return stored & mask;
		}
	}
	return stored & mask;
}

// Snapshot file path (v2.27): the game's temp directory.
static NSString *DemoEditorEncryptedSnapshotPath(void) {
	return [NSTemporaryDirectory() stringByAppendingPathComponent:kDemoEditorSnapshotFileName];
}

// MARK: - v2.32 helpers: auto-detect strict parse, slide-aware addresses, backup paths

// Strict parse for auto-detect (feature 9): DemoEditorParseBits accepts
// a leading number and ignores the rest ("1.5" parses as int 1),
// which would invent phantom int targets. Auto mode needs the
// WHOLE string to be the number, so trailing junk fails.
static BOOL DemoEditorParseBitsStrict(NSString *text, DemoEditorValueType type, uint64_t *bitsOut) {
	if (text == nil || bitsOut == NULL) {
		return NO;
	}
	NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
	if (trimmed.length == 0) {
		return NO;
	}
	if (!DemoEditorParseBits(trimmed, type, bitsOut)) {
		return NO;
	}
	const char *cText = [trimmed UTF8String];
	char *end = NULL;
	switch (type) {
		case DemoEditorValueTypeInt32:
		case DemoEditorValueTypeInt64:
			(void)strtoll(cText, &end, 10);
			break;
		case DemoEditorValueTypeFloat:
			(void)strtof(cText, &end);
			break;
		case DemoEditorValueTypeDouble:
			(void)strtod(cText, &end);
			break;
		default:
			return NO;
	}
	return end != NULL && *end == '\0';
}

// Slide-aware addresses (feature 6). One loaded image's address
// range: walk its LC_SEGMENT_64 commands. baseUnslid is the
// lowest segment vmaddr WITHOUT the slide; the loaded base is
// baseUnslid + slide. Pure dyld calls — no by-name lookup, no
// interposed symbol in the path.
static BOOL DemoEditorImageRangeForIndex(uint32_t index, uint64_t *baseUnslidOut, int64_t *slideOut, uint64_t *endOut, const char **nameOut) {
	const struct mach_header *header = _dyld_get_image_header(index);
	if (header == NULL) {
		return NO;
	}
	const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
	int64_t slide = _dyld_get_image_vmaddr_slide(index);
	uintptr_t cursor = (uintptr_t)header64 + sizeof(struct mach_header_64);
	uint64_t low = UINT64_MAX, high = 0;
	for (uint32_t i = 0; i < header64->ncmds; i++) {
		struct load_command *cmd = (struct load_command *)cursor;
		if (cmd->cmd == LC_SEGMENT_64) {
			struct segment_command_64 *seg = (struct segment_command_64 *)cursor;
			uint64_t start = seg->vmaddr + (uint64_t)slide;
			uint64_t end = start + seg->vmsize;
			if (start < low) {
				low = start;
			}
			if (end > high) {
				high = end;
			}
		}
		cursor += cmd->cmdsize;
	}
	if (low == UINT64_MAX) {
		return NO;
	}
	if (baseUnslidOut != NULL) {
		*baseUnslidOut = low - (uint64_t)slide;
	}
	if (slideOut != NULL) {
		*slideOut = slide;
	}
	if (endOut != NULL) {
		*endOut = high;
	}
	if (nameOut != NULL) {
		*nameOut = _dyld_get_image_name(index);
	}
	return YES;
}

// Which image owns this address (if any), and its unslid base
// + current slide. A heap address belongs to no image.
static BOOL DemoEditorImageInfoForAddress(uint64_t address, uint64_t *baseUnslidOut, int64_t *slideOut, NSString **imageNameOut) {
	uint32_t count = _dyld_image_count();
	for (uint32_t i = 0; i < count; i++) {
		uint64_t base = 0, end = 0;
		int64_t slide = 0;
		const char *name = NULL;
		if (!DemoEditorImageRangeForIndex(i, &base, &slide, &end, &name)) {
			continue;
		}
		uint64_t start = base + (uint64_t)slide;
		if (address >= start && address < end) {
			if (baseUnslidOut != NULL) {
				*baseUnslidOut = base;
			}
			if (slideOut != NULL) {
				*slideOut = slide;
			}
			if (imageNameOut != NULL) {
				*imageNameOut = (name != NULL) ? [NSString stringWithUTF8String:name] : nil;
			}
			return YES;
		}
	}
	return NO;
}

// Re-resolve a saved value for THIS launch: find the image by
// file name (last path component — the container path changes
// on reinstall, so the full path is never matched) and re-add
// the CURRENT slide to the stored relative offset.
static BOOL DemoEditorResolveSavedAddress(NSString *imageName, uint64_t relOffset, uint64_t *addressOut) {
	if (imageName == nil || imageName.length == 0 || addressOut == NULL) {
		return NO;
	}
	NSString *wantedBase = [imageName lastPathComponent];
	uint32_t count = _dyld_image_count();
	for (uint32_t i = 0; i < count; i++) {
		uint64_t base = 0, end = 0;
		int64_t slide = 0;
		const char *name = NULL;
		if (!DemoEditorImageRangeForIndex(i, &base, &slide, &end, &name)) {
			continue;
		}
		if (name == NULL) {
			continue;
		}
		NSString *candidate = [NSString stringWithUTF8String:name];
		if (![[candidate lastPathComponent] isEqualToString:wantedBase]) {
			continue;
		}
		*addressOut = base + (uint64_t)slide + relOffset;
		return YES;
	}
	return NO;
}

// Fill a result's slide-aware fields from its current address,
// at save time. Heap values get relocatable = NO (see the
// DemoEditorResult property comment).
static void DemoEditorFillRelocationForResult(DemoEditorResult *result) {
	if (result == nil) {
		return;
	}
	uint64_t base = 0;
	int64_t slide = 0;
	NSString *name = nil;
	if (DemoEditorImageInfoForAddress(result.address, &base, &slide, &name)) {
		result.relocatable = YES;
		result.relOffset = result.address - base - (uint64_t)slide;
		result.imageName = name;
		result.slideAtSave = slide;
	} else {
		result.relocatable = NO;
		result.relOffset = 0;
		result.imageName = nil;
		result.slideAtSave = 0;
	}
	// Either way the relocation question was answered at save
	// time, so this entry carries relocation info from now on.
	result.relocationKnown = YES;
}

// v2.32 feature 8: the backup root inside the game's Library/.
static NSString *DemoEditorBackupRootPath(void) {
	return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library"] stringByAppendingPathComponent:kDemoEditorBackupDirName];
}

// MARK: - DemoEditor (scan engine + freeze + saved list)

@interface DemoEditor : NSObject

+ (instancetype)shared;
- (void)setup;

// Memory access (own process — the dylib runs inside the game).
- (BOOL)readBitsAt:(uint64_t)address type:(DemoEditorValueType)type bitsOut:(uint64_t *)bitsOut;
- (BOOL)writeBits:(uint64_t)bits at:(uint64_t)address type:(DemoEditorValueType)type;

// Search / refine. Results live in _results; the menu reads them.
- (void)searchExact:(NSString *)text
			   type:(DemoEditorValueType)type
		 completion:(void (^)(NSUInteger count, BOOL capped, NSString *error))completion;
- (void)refineExact:(NSString *)text completion:(void (^)(NSUInteger count, NSString *error))completion;
- (void)refineFuzzy:(DemoEditorRefineMode)mode completion:(void (^)(NSUInteger count))completion;

// Encrypted search (v2.27, differential — never guesses keys):
// takeEncryptedSnapshot writes the raw bytes of every writable
// region to the snapshot file and records the region table;
// searchEncrypted compares the snapshot words with a fresh
// re-read for the new displayed value. Snapshot completion
// reports (success, truncated, error); compare completion is
// identical to searchExact (count, capped, error).
- (void)takeEncryptedSnapshot:(NSString *)text
						 type:(DemoEditorValueType)type
				   completion:(void (^)(BOOL success, BOOL truncated, NSString *error))completion;
- (void)searchEncrypted:(NSString *)text completion:(void (^)(NSUInteger count, BOOL capped, NSString *error))completion;

// Safe count of the results list (v2.17): the results ivar was once
// seen holding a non-array object (crash log: -[OS_xpc_array count]),
// which aborts the game when the table asks for its row count.
// This reads the list defensively and repairs a corrupt ivar.
- (NSUInteger)safeResultsCount;

// Freeze: the background thread re-writes every frozen result.
- (void)setFrozen:(BOOL)frozen forResult:(DemoEditorResult *)result;
- (void)freezeLoop;

// Saved list (per game, in the game's own NSUserDefaults).
- (void)loadSaved;
- (void)persistSaved;
- (void)saveResult:(DemoEditorResult *)result;
- (void)removeSaved:(DemoEditorResult *)result;
- (void)applySaved:(DemoEditorResult *)result;

// v2.32 feature 6 (auto-apply): write every saved value back
// at launch (delayed, from setup — the game has to exist first),
// using the slide-resolved address loadSaved computed. Entries
// whose address could not be resolved (an image that is gone,
// address 0) and known heap values (relocationKnown &&
// !relocatable — a v2.32 save, never an old save: see DemoEditorResult)
// are skipped, never written blind. Counts land in
// autoApplyApplied / autoApplySkipped for the menu status line.
- (void)autoApplySaved;

// v2.32 feature 8 (save backup): copy the game's Documents and
// Library/Preferences into the backup folder BEFORE the first
// edit of the session. Returns an Iraqi status message, or nil
// when the backup was already done this session (once only).
- (NSString *)backupSaveIfNeeded;
// One-tap restore: copy the backup back over the live save
// files. Completion runs on the main queue.
- (void)restoreBackupWithCompletion:(void (^)(BOOL success, NSString *message))completion;

@property (nonatomic, strong) NSMutableArray<DemoEditorResult *> *results;
@property (nonatomic, strong) NSMutableArray<DemoEditorResult *> *saved;
@property (nonatomic, strong) NSMutableArray<DemoEditorResult *> *frozen;
@property (nonatomic, assign) DemoEditorValueType currentType;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, assign) BOOL freezeRunning;

// Encrypted-search snapshot state (v2.27). snapshotRegions is
// an NSArray of NSDictionary @{@"start":@(addr),
// @"size":@(size), @"offset":@(fileOffset)}; snapshotBitsA is
// the parsed displayed value A the snapshot was taken for.
@property (nonatomic, assign) BOOL snapshotValid;
@property (nonatomic, assign) BOOL snapshotTruncated;
@property (nonatomic, assign) DemoEditorValueType snapshotType;
@property (nonatomic, assign) uint64_t snapshotBitsA;
@property (nonatomic, strong) NSArray<NSDictionary *> *snapshotRegions;

// v2.32 feature 6: auto-apply outcome (see autoApplySaved).
@property (nonatomic, assign) NSUInteger autoApplyApplied;
@property (nonatomic, assign) NSUInteger autoApplySkipped;
// v2.32 feature 8: YES once the backup ran this session.
@property (nonatomic, assign) BOOL backupDoneThisSession;

@end

@implementation DemoEditor

+ (instancetype)shared {
	static DemoEditor *shared = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		shared = [[DemoEditor alloc] init];
	});
	return shared;
}

- (instancetype)init {
	self = [super init];
	if (self != nil) {
		// v2.19: these MUST be owned (+1), not autoreleased.
		// This file is compiled by the Run Script with plain
		// clang (no -fobjc-arc, manual reference counting), so a
		// direct ivar assignment bypasses the `strong` setter
		// and retains NOTHING. `[NSMutableArray array]` is
		// autoreleased: it died when the launch runloop turn
		// ended, and all three ivars dangled from then on —
		// the freed memory was later reused by another object
		// (an OS_xpc_array in crash 1, a game NSArray of
		// NSNumbers in crash 2), so the table crashed the
		// instant it touched the list on the first menu open.
		// `[[NSMutableArray alloc] init]` owns the array.
		_results = [[NSMutableArray alloc] init];
		_saved = [[NSMutableArray alloc] init];
		_frozen = [[NSMutableArray alloc] init];
		_currentType = DemoEditorValueTypeInt32;
		[self loadSaved];
	}
	return self;
}

- (void)setup {
	// The floating-button window is created by the overlay below,
	// on the main queue, from the constructor. Kept so the
	// constructor reads like the other overlays (shared -> setup).
	// v2.32 feature 6 (auto-apply): the saved values apply
	// themselves a few seconds after launch — NOT at once, so
	// the game has finished launching and created its data
	// first (an immediate write could land before the game
	// initialised the value and be overwritten). Frozen values
	// do not depend on this: the freeze loop re-writes them
	// every 0.25s from launch anyway.
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[[DemoEditor shared] autoApplySaved];
	});
}

// v2.17: defensive count of the results list. The results ivar
// was once seen holding a non-array object (crash log 2026-11-28:
// -[OS_xpc_array count]: unrecognized selector, SIGABRT, on the
// first menu open) — the table's numberOfRowsInSection: sends
// count to whatever the ivar holds, and a non-array aborts the
// game. If the ivar is ever not an NSArray, replace it with an
// empty array (self-healing: the next search rebuilds it) and
// report 0 instead of crashing.
- (NSUInteger)safeResultsCount {
	NSArray *list = self.results;
	if (![list isKindOfClass:[NSArray class]]) {
		self.results = [NSMutableArray array];
		return 0;
	}
	return list.count;
}

// MARK: Memory access

- (BOOL)readBitsAt:(uint64_t)address type:(DemoEditorValueType)type bitsOut:(uint64_t *)bitsOut {
	if (bitsOut == NULL) {
		return NO;
	}
	size_t size = DemoEditorSizeForType(type);
	vm_offset_t data = 0;
	mach_msg_type_number_t dataCount = 0;
	kern_return_t kr = vm_read(mach_task_self(), (vm_address_t)address, (vm_size_t)size, &data, &dataCount);
	if (kr != KERN_SUCCESS || dataCount < size) {
		if (kr == KERN_SUCCESS) {
			vm_deallocate(mach_task_self(), data, dataCount);
		}
		return NO;
	}
	*bitsOut = 0;
	memcpy(bitsOut, (const void *)data, size);
	vm_deallocate(mach_task_self(), data, dataCount);
	return YES;
}

// v2.26: the write now fights back when the page is protected.
// vm_write alone fails on a read-only page, and some games flip
// their value pages to read-only between frames (or map them
// that way) — that is the "اللعبة حامية هاي الذاكرة" failure the
// user saw on 0x106f05b60 (frozen at 155, live read 0). This
// process OWNS this memory, so: try the plain write first, and
// only if it fails, make the page writable with vm_protect,
// retry, and restore the original protection either way. This
// is the standard value-editor approach. It cannot help a
// genuinely dead address (freed/reallocated — the game moved
// the value, the read already shows 0) or a shared/file
// mapping the kernel refuses to make writable: those still
// report NO, honestly.
- (BOOL)writeBits:(uint64_t)bits at:(uint64_t)address type:(DemoEditorValueType)type {
	size_t size = DemoEditorSizeForType(type);
	kern_return_t kr = vm_write(mach_task_self(), (vm_address_t)address, (vm_offset_t)&bits, (mach_msg_type_number_t)size);
	if (kr == KERN_SUCCESS) {
		return YES;
	}
	// Find the region so we know the current protection to
	// restore afterwards (mach_vm_region is already declared
	// at the top of this file).
	mach_vm_address_t regionAddress = (mach_vm_address_t)address;
	mach_vm_size_t regionSize = 0;
	vm_region_basic_info_data_64_t info;
	mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
	mach_port_t objectName = MACH_PORT_NULL;
	if (mach_vm_region(mach_task_self(), &regionAddress, &regionSize,
						VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
						&infoCount, &objectName) != KERN_SUCCESS) {
		// No region there at all — dead/stale address.
		return NO;
	}
	if (objectName != MACH_PORT_NULL) {
		mach_port_deallocate(mach_task_self(), objectName);
	}
	vm_prot_t oldProtection = info.protection;
	if ((oldProtection & VM_PROT_WRITE) != 0) {
		// Already writable and vm_write still failed — the
		// address is dead or unmapped; protection is not the
		// problem, and flipping it would change nothing.
		return NO;
	}
	// vm_protect works on whole pages: round the value down to
	// its page and protect the page(s) it spans.
	vm_address_t page = (vm_address_t)address & ~(vm_address_t)(vm_page_size - 1);
	vm_size_t span = (vm_size_t)((address + size - page + vm_page_size - 1) & ~(vm_size_t)(vm_page_size - 1));
	if (vm_protect(mach_task_self(), page, span, FALSE, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
		// The kernel refuses to make this mapping writable
		// (shared/file mapping) — report it, do not fake it.
		return NO;
	}
	kr = vm_write(mach_task_self(), (vm_address_t)address, (vm_offset_t)&bits, (mach_msg_type_number_t)size);
	// Always restore the original protection, success or not,
	// so the game never notices the page was opened.
	vm_protect(mach_task_self(), page, span, FALSE, oldProtection);
	return kr == KERN_SUCCESS;
}

// MARK: Search

- (void)searchExact:(NSString *)text
			   type:(DemoEditorValueType)type
		 completion:(void (^)(NSUInteger count, BOOL capped, NSString *error))completion {
	// v2.32 feature 9 (auto-detect): one scan, up to four
	// bit-patterns — int32, int64, float, double — instead of
	// making the user pick the type. A plain type is the same
	// code with a single target. Strict parse for auto (see
	// DemoEditorParseBitsStrict): "1.5" must not invent an int target
	// of 1. The targets are built INSIDE the block below, so
	// the block only captures `text` and `type` — no stack
	// array crosses into it.
	if (type == DemoEditorValueTypeAuto) {
		static const DemoEditorValueType autoTypes[] = { DemoEditorValueTypeInt32, DemoEditorValueTypeInt64, DemoEditorValueTypeFloat, DemoEditorValueTypeDouble };
		BOOL any = NO;
		for (NSUInteger t = 0; t < 4; t++) {
			uint64_t bits = 0;
			if (DemoEditorParseBitsStrict(text, autoTypes[t], &bits)) {
				any = YES;
				break;
			}
		}
		if (!any) {
			if (completion != NULL) {
				completion(0, NO, DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع."));
			}
			return;
		}
	} else {
		uint64_t targetBits = 0;
		if (!DemoEditorParseBits(text, type, &targetBits)) {
			if (completion != NULL) {
				completion(0, NO, DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع."));
			}
			return;
		}
	}
	if (self.scanning) {
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"البحث شغال بعد — انتظر يخلص."));
		}
		return;
	}
	self.scanning = YES;
	self.currentType = type;

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		typedef struct { DemoEditorValueType type; uint64_t bits; size_t size; uint64_t mask; } DemoEditorAutoTarget;
		DemoEditorAutoTarget targets[4];
		NSUInteger targetCount = 0;
		if (type == DemoEditorValueTypeAuto) {
			static const DemoEditorValueType autoTypes[] = { DemoEditorValueTypeInt32, DemoEditorValueTypeInt64, DemoEditorValueTypeFloat, DemoEditorValueTypeDouble };
			for (NSUInteger t = 0; t < 4; t++) {
				uint64_t bits = 0;
				if (!DemoEditorParseBitsStrict(text, autoTypes[t], &bits)) {
					continue;
				}
				targets[targetCount].type = autoTypes[t];
				targets[targetCount].bits = bits;
				targets[targetCount].size = DemoEditorSizeForType(autoTypes[t]);
				targets[targetCount].mask = DemoEditorMaskForType(autoTypes[t]);
				targetCount++;
			}
		} else {
			uint64_t targetBits = 0;
			// Cannot fail: the same parse succeeded above.
			DemoEditorParseBits(text, type, &targetBits);
			targets[0].type = type;
			targets[0].bits = targetBits;
			targets[0].size = DemoEditorSizeForType(type);
			targets[0].mask = DemoEditorMaskForType(type);
			targetCount = 1;
		}
		NSMutableArray<DemoEditorResult *> *found = [[NSMutableArray alloc] init];
		BOOL capped = NO;

		mach_vm_address_t address = 0;
		mach_vm_size_t size = 0;
		vm_region_basic_info_data_64_t info;
		mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
		mach_port_t objectName = MACH_PORT_NULL;

		while (mach_vm_region(mach_task_self(), &address, &size,
							  VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
							  &infoCount, &objectName) == KERN_SUCCESS) {
			mach_vm_address_t regionStart = address;
			mach_vm_size_t regionSize = size;
			if (objectName != MACH_PORT_NULL) {
				mach_port_deallocate(mach_task_self(), objectName);
				objectName = MACH_PORT_NULL;
			}
			if (regionSize == 0) {
				break;
			}
			// Next region: mach_vm_region keeps scanning from the
			// address we pass in, so advance past this one now.
			address += size;
			infoCount = VM_REGION_BASIC_INFO_COUNT_64;

			// Only readable+WRITABLE regions can hold a value the
			// player can change. Read-only mappings (__TEXT,
			// __LINKEDIT, the dyld shared cache) can only hold
			// constants — and they are the biggest, most exotic
			// mappings in the task, the ones vm_read is most
			// likely to fault on. Skipping them also makes the
			// scan orders of magnitude faster.
			if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) {
				continue;
			}

			mach_vm_address_t offset = 0;
			while (offset < regionSize && !capped) {
				vm_size_t chunk = (vm_size_t)MIN((uint64_t)kDemoEditorChunkSize, (uint64_t)(regionSize - offset));
				vm_offset_t data = 0;
				mach_msg_type_number_t dataCount = 0;
				kern_return_t kr = vm_read(mach_task_self(), regionStart + offset, chunk, &data, &dataCount);
				if (kr != KERN_SUCCESS) {
					offset += chunk;
					continue;
				}
				const uint8_t *bytes = (const uint8_t *)data;
				// Step one byte at a time: a value can sit at ANY
				// address, not only at a multiple of its size.
				// Stepping by the value size would miss most hits.
				// v2.32 auto: test every target at this offset.
				// One address yields at most ONE row — the first
				// matching type wins (int32, then int64, then
				// float, then double) — so the same address never
				// appears twice under two types. Each row keeps
				// the type that matched it, and the table shows
				// that type (see cellForRowAtIndexPath).
				// A match compares only the value bytes: for
				// 4-byte types the high bytes of `bits` are zero.
				for (vm_size_t i = 0; i + 4 <= dataCount; i += 1) {
					DemoEditorResult *result = nil;
					for (NSUInteger t = 0; t < targetCount; t++) {
						size_t valueSize = targets[t].size;
						if (i + valueSize > dataCount) {
							continue;
						}
						uint64_t bits = 0;
						memcpy(&bits, bytes + i, valueSize);
						if ((bits & targets[t].mask) != (targets[t].bits & targets[t].mask)) {
							continue;
						}
						result = [[DemoEditorResult alloc] init];
						result.address = (uint64_t)(regionStart + offset + i);
						result.bits = targets[t].bits;
						result.type = targets[t].type;
						break;
					}
					if (result == nil) {
						continue;
					}
					[found addObject:result];
					[result release];
					if (found.count >= kDemoEditorMaxResults) {
						capped = YES;
						break;
					}
				}
				vm_deallocate(mach_task_self(), data, dataCount);
				offset += chunk;
			}
			if (capped) {
				break;
			}
		}

		dispatch_async(dispatch_get_main_queue(), ^{
			self.results = found;
			self.scanning = NO;
			if (completion != NULL) {
				NSString *error = nil;
				if (found.count == 0) {
					error = DemoLoc(@"ما لگيت هاي القيمة — جرّب نوع ثاني أو رقم ثاني.");
				} else if (capped) {
					error = DemoLoc(@"النتائج هواي (فوق 100 ألف) — غيّر القيمة باللعبة وبعدين ضيّق البحث.");
				}
				completion(found.count, capped, error);
			}
		});
		[found release];
	});
}

// Re-read every stored address and keep only the ones that now
// hold the new exact value.
- (void)refineExact:(NSString *)text completion:(void (^)(NSUInteger count, NSString *error))completion {
	// v2.32 auto: an auto search leaves rows of MIXED types, so
	// the target is parsed per row, in that row's own type —
	// parsing once with currentType (Auto) would read every row
	// as 4 bytes and compare the wrong width. A plain search
	// still parses once up front, as before.
	DemoEditorValueType type = self.currentType;
	uint64_t targetBits = 0;
	if (type != DemoEditorValueTypeAuto && !DemoEditorParseBits(text, type, &targetBits)) {
		if (completion != NULL) {
			completion([self safeResultsCount], DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع."));
		}
		return;
	}
	if (self.scanning) {
		if (completion != NULL) {
			completion([self safeResultsCount], DemoLoc(@"البحث شغال بعد — انتظر يخلص."));
		}
		return;
	}
	self.scanning = YES;
	NSArray<DemoEditorResult *> *previous = [self.results copy];

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSMutableArray<DemoEditorResult *> *kept = [[NSMutableArray alloc] init];
		for (DemoEditorResult *result in previous) {
			DemoEditorValueType rowType = (type == DemoEditorValueTypeAuto) ? result.type : type;
			uint64_t rowTarget = targetBits;
			if (type == DemoEditorValueTypeAuto && !DemoEditorParseBits(text, rowType, &rowTarget)) {
				continue;
			}
			size_t valueSize = DemoEditorSizeForType(rowType);
			uint64_t mask = (valueSize == 8) ? UINT64_MAX : ((1ULL << (valueSize * 8)) - 1);
			uint64_t now = 0;
			if (![self readBitsAt:result.address type:rowType bitsOut:&now]) {
				continue;
			}
			if ((now & mask) != (rowTarget & mask)) {
				continue;
			}
			result.bits = now;
			[kept addObject:result];
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			self.results = kept;
			self.scanning = NO;
			if (completion != NULL) {
				NSString *error = nil;
				if (kept.count == 0) {
					error = DemoLoc(@"ما بقى ولا نتيجة — ابدأ بحث جديد.");
				}
				completion(kept.count, error);
			}
		});
		[kept release];
		[previous release];
	});
}

// Fuzzy refine: compare each stored address's CURRENT value with
// the value it held when it was found (or last refined).
- (void)refineFuzzy:(DemoEditorRefineMode)mode completion:(void (^)(NSUInteger count))completion {
	if (self.scanning) {
		if (completion != NULL) {
			completion([self safeResultsCount]);
		}
		return;
	}
	self.scanning = YES;
	DemoEditorValueType type = self.currentType;
	NSArray<DemoEditorResult *> *previous = [self.results copy];

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSMutableArray<DemoEditorResult *> *kept = [[NSMutableArray alloc] init];
		for (DemoEditorResult *result in previous) {
			// v2.32 auto: mixed-type rows compare in their own
			// type, not in currentType (Auto has no width).
			DemoEditorValueType rowType = (type == DemoEditorValueTypeAuto) ? result.type : type;
			uint64_t now = 0;
			if (![self readBitsAt:result.address type:rowType bitsOut:&now]) {
				continue;
			}
			int cmp = DemoEditorCompareBits(now, result.bits, rowType);
			BOOL keep = NO;
			switch (mode) {
				case DemoEditorRefineChanged: keep = (cmp != 0); break;
				case DemoEditorRefineUnchanged: keep = (cmp == 0); break;
				case DemoEditorRefineIncreased: keep = (cmp > 0); break;
				case DemoEditorRefineDecreased: keep = (cmp < 0); break;
			}
			if (!keep) {
				continue;
			}
			result.bits = now;
			[kept addObject:result];
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			self.results = kept;
			self.scanning = NO;
			if (completion != NULL) {
				completion(kept.count);
			}
		});
		[kept release];
		[previous release];
	});
}

// MARK: Encrypted search (v2.27)
//
// DIFFERENTIAL, never guessing: the game stores the displayed
// value A transformed (XOR key, or * K). The snapshot freezes
// the raw stored bytes at A; the compare re-reads them live at
// B and tests, per aligned word, whether the SAME transform
// explains both stored words. No key is ever guessed — the
// key/constant is DERIVED from the two stored words and the
// two displayed values.

- (void)takeEncryptedSnapshot:(NSString *)text
						 type:(DemoEditorValueType)type
				   completion:(void (^)(BOOL success, BOOL truncated, NSString *error))completion {
	// Integers only: XOR / multiply are integer rules.
	// v2.32 auto: the encrypted search needs ONE integer type —
	// "تلقائي" has no single width, so it is refused here
	// instead of silently snapshotting as the wrong type.
	if (type == DemoEditorValueTypeAuto) {
		if (completion != NULL) {
			completion(NO, NO, DemoLoc(@"البحث المشفّر يحتاج نوع صحيح أو كبير — بدّل النوع."));
		}
		return;
	}
	if (type == DemoEditorValueTypeFloat || type == DemoEditorValueTypeDouble) {
		if (completion != NULL) {
			completion(NO, NO, DemoLoc(@"البحث المشفّر يشتغل على صحيح وكبير بس — بدّل النوع."));
		}
		return;
	}
	uint64_t bitsA = 0;
	if (!DemoEditorParseBits(text, type, &bitsA)) {
		if (completion != NULL) {
			completion(NO, NO, DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع."));
		}
		return;
	}
	if (self.scanning) {
		if (completion != NULL) {
			completion(NO, NO, DemoLoc(@"البحث شغال بعد — انتظر يخلص."));
		}
		return;
	}
	self.scanning = YES;
	NSString *path = DemoEditorEncryptedSnapshotPath();

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		// A new snapshot replaces the old one: delete it first,
		// so a failed snapshot never leaves a stale file that
		// a later compare would mistake for a fresh one.
		[[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
		NSMutableArray<NSDictionary *> *regions = [[NSMutableArray alloc] init];
		BOOL truncated = NO;
		BOOL wroteAnything = NO;
		uint64_t totalWritten = 0;
		NSString *error = nil;

		FILE *file = fopen([path UTF8String], "wb");
		if (file == NULL) {
			dispatch_async(dispatch_get_main_queue(), ^{
				self.scanning = NO;
				if (completion != NULL) {
					completion(NO, NO, DemoLoc(@"ما قدرت أحفظ اللقطة — جرّب مرة ثانية."));
				}
			});
			[regions release];
			return;
		}

		mach_vm_address_t address = 0;
		mach_vm_size_t size = 0;
		vm_region_basic_info_data_64_t info;
		mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
		mach_port_t objectName = MACH_PORT_NULL;

		while (mach_vm_region(mach_task_self(), &address, &size,
							  VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
							  &infoCount, &objectName) == KERN_SUCCESS) {
			mach_vm_address_t regionStart = address;
			mach_vm_size_t regionSize = size;
			if (objectName != MACH_PORT_NULL) {
				mach_port_deallocate(mach_task_self(), objectName);
				objectName = MACH_PORT_NULL;
			}
			if (regionSize == 0) {
				break;
			}
			address += size;
			infoCount = VM_REGION_BASIC_INFO_COUNT_64;

			// Same writable-only rule as searchExact.
			if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) {
				continue;
			}
			// Cap: stop adding regions past 512MB. The region
			// is skipped whole (never half-written), so the
			// table stays exact: every recorded region is
			// fully present in the file.
			if (totalWritten + (uint64_t)regionSize > kDemoEditorSnapshotMaxBytes) {
				truncated = YES;
				break;
			}

			uint64_t regionOffset = totalWritten;
			uint64_t regionWritten = 0;
			BOOL regionOK = YES;
			mach_vm_address_t offset = 0;
			while (offset < regionSize) {
				vm_size_t chunk = (vm_size_t)MIN((uint64_t)kDemoEditorChunkSize, (uint64_t)(regionSize - offset));
				vm_offset_t data = 0;
				mach_msg_type_number_t dataCount = 0;
				kern_return_t kr = vm_read(mach_task_self(), regionStart + offset, chunk, &data, &dataCount);
				if (kr != KERN_SUCCESS) {
					// A chunk that cannot be read breaks the
					// region's byte-for-byte alignment: drop
					// the whole region, not just the chunk.
					regionOK = NO;
					break;
				}
				size_t written = fwrite((const void *)data, 1, dataCount, file);
				vm_deallocate(mach_task_self(), data, dataCount);
				if (written != dataCount) {
					regionOK = NO;
					break;
				}
				regionWritten += (uint64_t)written;
				offset += chunk;
			}
			if (!regionOK) {
				// Roll the file back to the region's start so
				// the next region still lands at a known offset.
				fseek(file, (long)regionOffset, SEEK_SET);
				if (ftruncate(fileno(file), (off_t)regionOffset) != 0) {
					// Truncate failed: the file is unusable.
					error = DemoLoc(@"ما قدرت أحفظ اللقطة — جرّب مرة ثانية.");
					break;
				}
				continue;
			}
			[regions addObject:@{
				@"start": @(regionStart),
				@"size": @(regionSize),
				@"offset": @(regionOffset),
			}];
			totalWritten += regionWritten;
			wroteAnything = YES;
		}
		fclose(file);

		if (error == nil && !wroteAnything) {
			error = DemoLoc(@"ما قدرت أقرأ ذاكرة اللعبة — جرّب مرة ثانية.");
		}
		if (error != nil) {
			[[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
		}
		NSArray<NSDictionary *> *keptRegions = [regions copy];
		[regions release];
		dispatch_async(dispatch_get_main_queue(), ^{
			self.scanning = NO;
			if (error == nil) {
				self.snapshotValid = YES;
				self.snapshotTruncated = truncated;
				self.snapshotType = type;
				self.snapshotBitsA = bitsA;
				self.snapshotRegions = keptRegions;
			} else {
				self.snapshotValid = NO;
				self.snapshotTruncated = NO;
				self.snapshotRegions = nil;
			}
			if (completion != NULL) {
				completion(error == nil, truncated, error);
			}
		});
		[keptRegions release];
	});
}

- (void)searchEncrypted:(NSString *)text completion:(void (^)(NSUInteger count, BOOL capped, NSString *error))completion {
	if (!self.snapshotValid) {
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"خذ لقطة أول شي."));
		}
		return;
	}
	// Capture the snapshot state now: the compare runs on a
	// background queue, and a new snapshot cannot start while
	// scanning, so these cannot change under it.
	DemoEditorValueType type = self.snapshotType;
	uint64_t bitsA = self.snapshotBitsA;
	NSArray<NSDictionary *> *regions = [self.snapshotRegions copy];
	NSString *path = DemoEditorEncryptedSnapshotPath();
	if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
		[regions release];
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"اللقطة راحت — خذ لقطة جديدة."));
		}
		return;
	}
	uint64_t bitsB = 0;
	if (!DemoEditorParseBits(text, type, &bitsB)) {
		[regions release];
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع."));
		}
		return;
	}
	// A zero delta matches EVERYTHING (sA ^ sB == 0 for any word
	// that did not change, and 0*B == 0*A), so it is refused
	// outright instead of flooding the results list.
	if (bitsB == bitsA) {
		[regions release];
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"ما غيّرت الرقم — غيّر القيمة باللعبة وبعدين دوس دوّر."));
		}
		return;
	}
	if (self.scanning) {
		[regions release];
		if (completion != NULL) {
			completion(0, NO, DemoLoc(@"البحث شغال بعد — انتظر يخلص."));
		}
		return;
	}
	self.scanning = YES;
	self.currentType = type;
	size_t valueSize = DemoEditorSizeForType(type);
	uint64_t mask = DemoEditorMaskForType(type);
	uint64_t delta = (bitsA ^ bitsB) & mask;
	// Lookup table: snapshot region by its start address.
	NSMutableDictionary<NSNumber *, NSDictionary *> *byStart = [[NSMutableDictionary alloc] init];
	for (NSDictionary *region in regions) {
		byStart[region[@"start"]] = region;
	}
	[regions release];

	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSMutableArray<DemoEditorResult *> *found = [[NSMutableArray alloc] init];
		BOOL capped = NO;

		FILE *file = fopen([path UTF8String], "rb");
		if (file == NULL) {
			dispatch_async(dispatch_get_main_queue(), ^{
				self.scanning = NO;
				if (completion != NULL) {
					completion(0, NO, DemoLoc(@"اللقطة راحت — خذ لقطة جديدة."));
				}
			});
			[byStart release];
			[found release];
			return;
		}

		mach_vm_address_t address = 0;
		mach_vm_size_t size = 0;
		vm_region_basic_info_data_64_t info;
		mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
		mach_port_t objectName = MACH_PORT_NULL;

		while (mach_vm_region(mach_task_self(), &address, &size,
							  VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
							  &infoCount, &objectName) == KERN_SUCCESS && !capped) {
			mach_vm_address_t regionStart = address;
			mach_vm_size_t regionSize = size;
			if (objectName != MACH_PORT_NULL) {
				mach_port_deallocate(mach_task_self(), objectName);
				objectName = MACH_PORT_NULL;
			}
			if (regionSize == 0) {
				break;
			}
			address += size;
			infoCount = VM_REGION_BASIC_INFO_COUNT_64;

			if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) {
				continue;
			}
			// Exact start match only. A region that moved or
			// resized between snapshot and compare is skipped
			// silently — its words no longer line up, and
			// guessing an offset would fake results.
			NSDictionary *snapRegion = byStart[@(regionStart)];
			if (snapRegion == nil) {
				continue;
			}
			if ([snapRegion[@"size"] unsignedLongLongValue] != (uint64_t)regionSize) {
				continue;
			}
			uint64_t fileOffset = [snapRegion[@"offset"] unsignedLongLongValue];

			mach_vm_address_t offset = 0;
			while (offset < regionSize && !capped) {
				vm_size_t chunk = (vm_size_t)MIN((uint64_t)kDemoEditorChunkSize, (uint64_t)(regionSize - offset));
				// Snapshot bytes for this chunk.
				uint8_t *snapBytes = (uint8_t *)malloc(chunk);
				if (snapBytes == NULL) {
					offset += chunk;
					continue;
				}
				fseek(file, (long)(fileOffset + (uint64_t)offset), SEEK_SET);
				size_t snapRead = fread(snapBytes, 1, chunk, file);
				vm_offset_t data = 0;
				mach_msg_type_number_t dataCount = 0;
				kern_return_t kr = vm_read(mach_task_self(), regionStart + offset, chunk, &data, &dataCount);
				if (kr != KERN_SUCCESS || snapRead < chunk || dataCount < chunk) {
					if (kr == KERN_SUCCESS) {
						vm_deallocate(mach_task_self(), data, dataCount);
					}
					free(snapBytes);
					offset += chunk;
					continue;
				}
				const uint8_t *nowBytes = (const uint8_t *)data;
				// Aligned words only: region starts are
				// page-aligned, so stepping by valueSize from
				// the region start keeps absolute alignment.
				for (vm_size_t i = 0; i + valueSize <= dataCount; i += valueSize) {
					uint64_t sA = 0, sB = 0;
					memcpy(&sA, snapBytes + i, valueSize);
					memcpy(&sB, nowBytes + i, valueSize);
					sA &= mask;
					sB &= mask;
					DemoEditorResult *result = nil;
					// (a) XOR first: (sA ^ sB) == (A ^ B).
					// This also covers plain storage (key 0).
					if (((sA ^ sB) & mask) == delta) {
						result = [[DemoEditorResult alloc] init];
						result.transform = DemoEditorValueTransformXOR;
						result.transformParam = (sA ^ bitsA) & mask;
					} else if (bitsA != 0 && bitsB != 0) {
						// (b) Multiply, ONLY when A and B are
						// both non-zero — with A == 0 every
						// word satisfies sA*0 == sB*0. Signed
						// __int128 so no overflow can fake a
						// match on 64-bit values.
						BOOL mulMatch = NO;
						BOOL divisible = NO;
						uint64_t k = 0;
						if (valueSize == 4) {
							int32_t sa = 0, sb = 0, av = 0, bv = 0;
							uint64_t saB = sA, sbB = sB, aB = bitsA & mask, bB = bitsB & mask;
							memcpy(&sa, &saB, 4);
							memcpy(&sb, &sbB, 4);
							memcpy(&av, &aB, 4);
							memcpy(&bv, &bB, 4);
							mulMatch = ((__int128)sa * (__int128)bv == (__int128)sb * (__int128)av);
							if (mulMatch && av != 0 && (sa % av) == 0) {
								divisible = YES;
								int32_t kv = (int32_t)(sa / av);
								k = 0;
								memcpy(&k, &kv, 4);
							}
						} else {
							int64_t sa = (int64_t)sA, sb = (int64_t)sB;
							int64_t av = (int64_t)bitsA, bv = (int64_t)bitsB;
							mulMatch = ((__int128)sa * (__int128)bv == (__int128)sb * (__int128)av);
							if (mulMatch && av != 0 && (sa % av) == 0) {
								divisible = YES;
								k = (uint64_t)(sa / av);
							}
						}
						if (mulMatch) {
							result = [[DemoEditorResult alloc] init];
							result.transform = DemoEditorValueTransformMultiply;
							// K derivable only when it divides
							// evenly; otherwise param 0 marks
							// the result non-editable (see
							// DemoEditorStoredBitsForDisplayed).
							result.transformParam = divisible ? k : 0;
						}
					}
					if (result == nil) {
						continue;
					}
					result.address = (uint64_t)(regionStart + offset + i);
					result.bits = sB;
					result.type = type;
					[found addObject:result];
					[result release];
					if (found.count >= kDemoEditorMaxResults) {
						capped = YES;
						break;
					}
				}
				vm_deallocate(mach_task_self(), data, dataCount);
				free(snapBytes);
				offset += chunk;
			}
		}
		fclose(file);

		dispatch_async(dispatch_get_main_queue(), ^{
			self.results = found;
			self.scanning = NO;
			if (completion != NULL) {
				NSString *error = nil;
				if (found.count == 0) {
					error = DemoLoc(@"ما لگينا شي — جرّب غيّر الرقم أكثر.");
				} else if (capped) {
					error = DemoLoc(@"النتائج هواي (فوق 100 ألف) — غيّر الرقم أكثر وبعدين دوّر من جديد.");
				}
				completion(found.count, capped, error);
			}
		});
		[found release];
		[byStart release];
	});
}

// MARK: Freeze

- (void)setFrozen:(BOOL)frozen forResult:(DemoEditorResult *)result {
	@synchronized (self.frozen) {
		result.frozen = frozen;
		if (frozen) {
			if (![self.frozen containsObject:result]) {
				[self.frozen addObject:result];
			}
			if (!self.freezeRunning) {
				self.freezeRunning = YES;
				[NSThread detachNewThreadSelector:@selector(freezeLoop)
										 toTarget:self
									   withObject:nil];
			}
		} else {
			[self.frozen removeObject:result];
			if (self.frozen.count == 0) {
				// The loop sees the empty list and exits on its own.
				self.freezeRunning = NO;
			}
		}
	}
	[self persistSaved];
}

- (void)freezeLoop {
	@autoreleasepool {
		while (self.freezeRunning) {
			NSArray<DemoEditorResult *> *snapshot = nil;
			@synchronized (self.frozen) {
				snapshot = [self.frozen copy];
			}
			if (snapshot.count == 0) {
				[snapshot release];
				break;
			}
			for (DemoEditorResult *result in snapshot) {
				// v2.32 feature 6: a KNOWN heap value is never
				// read or written here — its saved address is
				// stale next launch and a recycled heap page
				// would still answer vm_read, so a read-then-
				// write would corrupt unrelated memory.
				// relocationKnown matters: an old (pre-2.32)
				// save carries no relocation info, so it is
				// NOT a known heap value and keeps the old
				// behaviour (frozen as before).
				if (result.relocationKnown && !result.relocatable) {
					continue;
				}
				uint64_t now = 0;
				if (![self readBitsAt:result.address type:result.type bitsOut:&now]) {
					continue;
				}
				[self writeBits:result.bits at:result.address type:result.type];
			}
			[snapshot release];
			snapshot = nil;
			[NSThread sleepForTimeInterval:kDemoEditorFreezeInterval];
		}
		self.freezeRunning = NO;
	}
}

// MARK: Saved list

- (void)loadSaved {
	NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:kDemoEditorSavedDefaultsKey];
	if (stored == nil) {
		return;
	}
	for (NSDictionary *dict in stored) {
		if (![dict isKindOfClass:[NSDictionary class]]) {
			continue;
		}
		DemoEditorResult *result = [[DemoEditorResult alloc] init];
		NSString *addressHex = dict[@"address"];
		result.address = strtoull([addressHex UTF8String], NULL, 0);
		result.bits = strtoull([dict[@"bits"] UTF8String], NULL, 0);
		result.type = (DemoEditorValueType)[dict[@"type"] integerValue];
		result.label = dict[@"label"];
		result.frozen = [dict[@"frozen"] boolValue];
		// v2.27: missing keys mean Plain/0 (pre-2.27 saved lists).
		result.transform = (DemoEditorValueTransform)[dict[@"transform"] integerValue];
		NSString *paramHex = dict[@"transformParam"];
		result.transformParam = (paramHex != nil) ? strtoull([paramHex UTF8String], NULL, 0) : 0;
		// v2.32 feature 6: resolve the slide-aware address for
		// THIS launch. A v2.32 save carries relOffset + image
		// (relocatable YES): the live address is base + current
		// slide + relOffset. An old save has neither key — it
		// keeps its absolute address as before (backward
		// compatible, but NOT slide-safe: auto-apply still
		// writes it, and the menu says so — see autoApplySaved).
		// A v2.32 save whose image is gone this launch resolves
		// to address 0: the entry stays in the list for manual
		// use, but auto-apply skips address 0 explicitly.
		// A v2.32 HEAP save keeps its stale absolute address
		// (it resolves to nothing, so there is no 0 to hide
		// behind) — it is skipped by the explicit
		// relocationKnown && !relocatable check in
		// autoApplySaved and freezeLoop, never by address 0.
		// relocationKnown is what tells the two apart: an old
		// save has no relocation keys, a v2.32 save does. The
		// explicit @"hasRelocation" flag is written by
		// persistSaved from v2.32-fix on; before that flag
		// existed, the presence of @"relocatable" itself is
		// the marker (v2.32 saves always wrote it, old saves
		// never had it). The flag wins when present, so a
		// later persist can never promote an old save into a
		// known heap value just by writing the relocatable key.
		if (dict[@"hasRelocation"] != nil) {
			result.relocationKnown = [dict[@"hasRelocation"] boolValue];
		} else {
			result.relocationKnown = (dict[@"relocatable"] != nil);
		}
		result.relocatable = [dict[@"relocatable"] boolValue];
		NSString *relHex = dict[@"relOffset"];
		result.relOffset = (relHex != nil) ? strtoull([relHex UTF8String], NULL, 0) : 0;
		result.imageName = dict[@"image"];
		result.slideAtSave = [dict[@"slide"] longLongValue];
		if (result.relocatable) {
			uint64_t resolved = 0;
			if (DemoEditorResolveSavedAddress(result.imageName, result.relOffset, &resolved)) {
				result.address = resolved;
			} else {
				result.address = 0;
			}
		}
		[self.saved addObject:result];
		if (result.frozen) {
			[self.frozen addObject:result];
		}
		[result release];
	}
	if (self.frozen.count > 0 && !self.freezeRunning) {
		self.freezeRunning = YES;
		[NSThread detachNewThreadSelector:@selector(freezeLoop)
								 toTarget:self
							   withObject:nil];
	}
}

- (void)persistSaved {
	NSMutableArray<NSDictionary *> *stored = [NSMutableArray array];
	NSMutableSet<NSString *> *seen = [NSMutableSet set];
	for (DemoEditorResult *result in self.saved) {
		// v2.32: unresolved entries all share address 0, so the
		// dedupe key cannot be the address alone — two different
		// unresolved values would collapse into one. Unresolved
		// rows key on image + relOffset instead.
		NSString *key = (result.address != 0)
			? [NSString stringWithFormat:@"a:0x%llx", (unsigned long long)result.address]
			: [NSString stringWithFormat:@"r:%@:0x%llx", result.imageName ?: @"", (unsigned long long)result.relOffset];
		if ([seen containsObject:key]) {
			continue;
		}
		[seen addObject:key];
		[stored addObject:@{
			@"address": [NSString stringWithFormat:@"0x%llx", (unsigned long long)result.address],
			@"bits": [NSString stringWithFormat:@"0x%llx", (unsigned long long)result.bits],
			@"type": @(result.type),
			@"label": result.label ?: @"",
			@"frozen": @(result.frozen),
			@"transform": @(result.transform),
			@"transformParam": [NSString stringWithFormat:@"0x%llx", (unsigned long long)result.transformParam],
			// v2.32 feature 6: slide-aware fields (see DemoEditorResult).
			@"relOffset": [NSString stringWithFormat:@"0x%llx", (unsigned long long)result.relOffset],
			@"image": result.imageName ?: @"",
			@"slide": @(result.slideAtSave),
			@"relocatable": @(result.relocatable),
			// v2.32 fix: explicit marker so loadSaved can tell
			// a known heap value from an old save that merely
			// lacks relocation info (see loadSaved).
			@"hasRelocation": @(result.relocationKnown),
		}];
	}
	[[NSUserDefaults standardUserDefaults] setObject:stored forKey:kDemoEditorSavedDefaultsKey];
}

- (void)saveResult:(DemoEditorResult *)result {
	// v2.32 feature 6: record WHERE the value lives relative
	// to its image before saving, so next launch can re-find
	// it under a new slide (see DemoEditorFillRelocationForResult).
	DemoEditorFillRelocationForResult(result);
	for (DemoEditorResult *existing in self.saved) {
		if (existing.address == result.address && result.address != 0) {
			existing.bits = result.bits;
			existing.type = result.type;
			existing.transform = result.transform;
			existing.transformParam = result.transformParam;
			existing.relOffset = result.relOffset;
			existing.imageName = result.imageName;
			existing.slideAtSave = result.slideAtSave;
			existing.relocatable = result.relocatable;
			existing.relocationKnown = result.relocationKnown;
			// v2.28: the frozen flag used to be dropped here —
			// freeze a result, then save it, and the saved row
			// showed unfrozen (and a relaunch never re-froze
			// it), while the search-tab row still showed
			// "مثبّت". The live freeze loop keeps holding the
			// search-tab instance; the flag only makes the
			// saved row and the relaunch agree with it.
			existing.frozen = result.frozen;
			[self persistSaved];
			return;
		}
	}
	DemoEditorResult *copy = [[DemoEditorResult alloc] init];
	copy.address = result.address;
	copy.bits = result.bits;
	copy.type = result.type;
	copy.transform = result.transform;
	copy.transformParam = result.transformParam;
	copy.relOffset = result.relOffset;
	copy.imageName = result.imageName;
	copy.slideAtSave = result.slideAtSave;
	copy.relocatable = result.relocatable;
	copy.relocationKnown = result.relocationKnown;
	copy.frozen = result.frozen;
	copy.label = result.label ?: DemoEditorStringForBits(DemoEditorDisplayedBitsForStored(result.bits, result.transform, result.transformParam, result.type), result.type);
	[self.saved addObject:copy];
	[copy release];
	[self persistSaved];
}

- (void)removeSaved:(DemoEditorResult *)result {
	[self.saved removeObject:result];
	@synchronized (self.frozen) {
		[self.frozen removeObject:result];
	}
	[self persistSaved];
}

- (void)applySaved:(DemoEditorResult *)result {
	// v2.32: an unresolved address (0) is never written to.
	if (result.address == 0) {
		return;
	}
	[self writeBits:result.bits at:result.address type:result.type];
}

// MARK: v2.32 feature 6 — auto-apply

- (void)autoApplySaved {
	NSUInteger applied = 0, skipped = 0;
	for (DemoEditorResult *result in self.saved) {
		// v2.32 fix: a KNOWN heap value is never written here
		// — its saved address is stale next launch, and a
		// recycled heap page would still accept the write, so
		// address 0 cannot be the guard (heap saves keep a
		// non-zero stale address). relocationKnown matters:
		// an old (pre-2.32) save carries no relocation info,
		// so it is NOT a known heap value and is applied as
		// before (see loadSaved). Skipped heap entries count
		// in autoApplySkipped, so the menu status reports them.
		if (result.relocationKnown && !result.relocatable) {
			skipped++;
			continue;
		}
		// Never write blind: address 0 means the value could
		// not be re-found this launch (its image is gone).
		// Writing to a stale absolute address could corrupt
		// unrelated memory — skipping is the honest choice,
		// and the menu status says how many were skipped.
		if (result.address == 0) {
			skipped++;
			continue;
		}
		// result.bits already holds the STORED bits (see
		// saveResult / DemoEditorStoredBitsForDisplayed), so this writes
		// exactly what the user saved, transform included.
		// Frozen values are re-written by the freeze loop too,
		// so this is a duplicate for them, not a conflict.
		if ([self writeBits:result.bits at:result.address type:result.type]) {
			applied++;
		} else {
			skipped++;
		}
	}
	self.autoApplyApplied = applied;
	self.autoApplySkipped = skipped;
}

// MARK: v2.32 feature 8 — save backup / restore

// Copy one tree (Documents or Library/Preferences) into the
// backup folder, mirroring subdirectories. Files over 50MB are
// skipped one by one; copying stops past 200MB total. Returns
// the file count through countOut and sets truncatedOut when
// the total cap stopped the copy early. Runs SYNCHRONOUSLY
// on the calling thread: both edit paths call it on the MAIN
// thread (backupSaveIfNeeded, from the edit handlers) and it
// must finish before the first edit lands, so it stalls the
// UI once per session, in proportion to the save size — that
// stall is deliberate, not a bug. Only RESTORE runs on a
// background queue (see restoreBackupWithCompletion).
- (void)copySaveTree:(NSString *)sourceRoot
			toBackup:(NSString *)destRoot
		   totalBytes:(uint64_t *)totalBytes
			fileCount:(NSUInteger *)fileCount
		   truncated:(BOOL *)truncated {
	NSFileManager *fm = [NSFileManager defaultManager];
	BOOL isDir = NO;
	if (![fm fileExistsAtPath:sourceRoot isDirectory:&isDir] || !isDir) {
		return;
	}
	NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:sourceRoot];
	NSString *relative = nil;
	while ((relative = [enumerator nextObject]) != nil) {
		if (*truncated) {
			return;
		}
		NSString *source = [sourceRoot stringByAppendingPathComponent:relative];
		NSString *dest = [destRoot stringByAppendingPathComponent:relative];
		BOOL entryIsDir = NO;
		if (![fm fileExistsAtPath:source isDirectory:&entryIsDir]) {
			continue;
		}
		if (entryIsDir) {
			[fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:NULL];
			continue;
		}
		NSDictionary *attrs = [fm attributesOfItemAtPath:source error:NULL];
		unsigned long long fileSize = [attrs[NSFileSize] unsignedLongLongValue];
		if (fileSize > kDemoEditorBackupMaxFileBytes) {
			continue;
		}
		if (*totalBytes + fileSize > kDemoEditorBackupMaxTotalBytes) {
			*truncated = YES;
			return;
		}
		NSString *parent = [dest stringByDeletingLastPathComponent];
		[fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:NULL];
		if ([fm copyItemAtPath:source toPath:dest error:NULL]) {
			*totalBytes += fileSize;
			(*fileCount)++;
		}
	}
}

- (NSString *)backupSaveIfNeeded {
	if (self.backupDoneThisSession) {
		return nil;
	}
	// Once per session even if it fails: retrying on every edit
	// would copy the (already edited) save over the backup.
	self.backupDoneThisSession = YES;
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *root = DemoEditorBackupRootPath();
	// A fresh backup replaces last session's: restore always
	// returns the state from just before the first edit of the
	// session that made it, never a stale one.
	[fm removeItemAtPath:root error:NULL];
	NSString *home = NSHomeDirectory();
	NSArray<NSArray<NSString *> *> *trees = @[
		@[[home stringByAppendingPathComponent:@"Documents"], @"Documents"],
		@[[home stringByAppendingPathComponent:@"Library/Preferences"], @"Preferences"],
	];
	uint64_t totalBytes = 0;
	NSUInteger fileCount = 0;
	BOOL truncated = NO;
	for (NSArray<NSString *> *tree in trees) {
		[self copySaveTree:tree[0]
				  toBackup:[root stringByAppendingPathComponent:tree[1]]
				totalBytes:&totalBytes
				 fileCount:&fileCount
				truncated:&truncated];
		if (truncated) {
			break;
		}
	}
	if (fileCount == 0) {
		return DemoLoc(@"ما لگيت ملفات حفظ أنسخها — ما انحفظت نسخة.");
	}
	if (truncated) {
		return [NSString stringWithFormat:DemoLoc(@"تم حفظ نسخة احتياطية (%lu ملف)، بس انقطعت — الحفظ أكبر من 200 ميغا."), (unsigned long)fileCount];
	}
	return [NSString stringWithFormat:DemoLoc(@"تم حفظ نسخة احتياطية من حفظ اللعبة (%lu ملف) قبل التعديل."), (unsigned long)fileCount];
}

- (void)restoreBackupWithCompletion:(void (^)(BOOL success, NSString *message))completion {
	NSString *root = DemoEditorBackupRootPath();
	NSFileManager *fm = [NSFileManager defaultManager];
	if (![fm fileExistsAtPath:root]) {
		if (completion != NULL) {
			completion(NO, DemoLoc(@"ما عندك نسخة محفوظة — النسخة تنحفظ قبل أول تعديل بالجلسة."));
		}
		return;
	}
	// Copying can take a moment on a big save: off the main
	// queue, completion back on it.
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSString *home = NSHomeDirectory();
		NSArray<NSArray<NSString *> *> *trees = @[
			@[[root stringByAppendingPathComponent:@"Documents"], [home stringByAppendingPathComponent:@"Documents"]],
			@[[root stringByAppendingPathComponent:@"Preferences"], [home stringByAppendingPathComponent:@"Library/Preferences"]],
		];
		NSUInteger fileCount = 0;
		for (NSArray<NSString *> *tree in trees) {
			// Mirror the backup tree back over the live
			// locations. copyItemAtPath fails where a file
			// already exists, so each live file is removed
			// just before its copy lands.
			NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:tree[0]];
			NSString *relative = nil;
			while ((relative = [enumerator nextObject]) != nil) {
				NSString *source = [tree[0] stringByAppendingPathComponent:relative];
				NSString *dest = [tree[1] stringByAppendingPathComponent:relative];
				BOOL entryIsDir = NO;
				if (![fm fileExistsAtPath:source isDirectory:&entryIsDir]) {
					continue;
				}
				if (entryIsDir) {
					[fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:NULL];
					continue;
				}
				NSString *parent = [dest stringByDeletingLastPathComponent];
				[fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:NULL];
				[fm removeItemAtPath:dest error:NULL];
				if ([fm copyItemAtPath:source toPath:dest error:NULL]) {
					fileCount++;
				}
			}
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (completion != NULL) {
				if (fileCount == 0) {
					completion(NO, DemoLoc(@"النسخة فاضية — ما استرجعت شي."));
				} else {
					completion(YES, [NSString stringWithFormat:DemoLoc(@"تم استرجاع النسخة (%lu ملف) — حفظ اللعبة رجع مثل ما كان قبل التعديل."), (unsigned long)fileCount]);
				}
			}
		});
	});
}

@end

// MARK: - DemoEditorMenuViewController (the in-game menu)

/// The menu itself. One screen with two tabs ("بحث" / "المحفوظات"):
/// type picker, value field, search / refine / fuzzy buttons, a
/// results table, and tap-a-row to edit / freeze / save. Built with
/// plain UIKit, no storyboards — the dylib has no bundle of its own.

@interface DemoEditorMenuViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UISegmentedControl *typeSeg;
@property (nonatomic, strong) UITextField *valueField;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISegmentedControl *tabSeg;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIButton *searchButton;
@property (nonatomic, strong) UIButton *refineButton;
@property (nonatomic, strong) UIStackView *fuzzyRow;
// v2.28: the fuzzy row's height constraint, kept so encrypted
// mode can collapse the row to 0 (see updateEncryptedUI).
// hidden=YES alone does NOT collapse it — the height
// constraint stays active and leaves a dead 34pt gap that
// eats the results table in landscape.
@property (nonatomic, strong) NSLayoutConstraint *fuzzyHeightConstraint;
// v2.27: encrypted mode — the "مشفّر" toggle at the leading
// side of the title row (mirroring "إغلاق" on the trailing
// side). ON: search becomes "خذ لقطة", refine becomes "دوّر",
// the fuzzy row hides. The snapshot survives turning the mode
// off (it only gates the compare).
// v2.28: the label stays "مشفّر" in both states — the FILL
// shows the state (green = ON, dark = OFF), instead of the
// old label that flipped to the other mode's name and read
// like a different button.
@property (nonatomic, strong) UIButton *encryptedToggleButton;
@property (nonatomic, assign) BOOL encryptedMode;

/// v2.26: the edit panel lives INSIDE the menu (see
/// showEditPanelForResult:). Two alert generations (2.24
/// key-window presenter, 2.25 fresh key-window presenter)
/// both failed on device the same way — the alert's field
/// showed a blinking caret and the keyboard, but typed keys
/// never landed and the prefill never appeared (video
/// 2026-11-28 07:10, on 2.25). The alert approach is dead:
/// no UIAlertController is used for editing any more, so
/// there is no presenter to track and no presentingHost.
@property (nonatomic, strong) UIView *editPanel;
@property (nonatomic, strong) UILabel *editAddressLabel;
@property (nonatomic, strong) UITextField *editField;
@property (nonatomic, strong) UILabel *editStatusLabel;
@property (nonatomic, strong) UIButton *editApplyButton;
@property (nonatomic, strong) UIButton *editFreezeButton;
@property (nonatomic, strong) UIButton *editSaveButton;
@property (nonatomic, strong) UIButton *editRemoveButton;
// v2.32 feature 7 (watch) + feature 8 (restore): the edit
// panel's third row. Watch toggles the on-screen live value;
// restore copies the pre-edit backup back over the save.
@property (nonatomic, strong) UIButton *editWatchButton;
@property (nonatomic, strong) UIButton *editRestoreButton;
@property (nonatomic, strong) DemoEditorResult *editingResult;
@property (nonatomic, assign) BOOL editingIsSavedTab;

// v2.32 feature 10 (live refresh): a timer that re-reads the
// visible rows' values while the menu is open. The overlay
// starts it in showMenu and stops it in hideMenu — the menu is
// a plain subview, never a child view controller, so
// viewDidAppear / viewWillDisappear never fire for it.
@property (nonatomic, strong) NSTimer *liveRefreshTimer;
- (void)startLiveRefresh;
- (void)stopLiveRefresh;
- (void)liveRefreshTick;

- (void)refreshTable;
- (void)setStatus:(NSString *)text;
- (NSString *)defaultStatusText;
- (void)hideEditPanel;
- (NSArray<DemoEditorResult *> *)currentList;
- (DemoEditorResult *)resultAtIndex:(NSInteger)index;

@end

@implementation DemoEditorMenuViewController

- (void)viewDidLoad {
	[super viewDidLoad];
	self.view.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.94];
	self.view.layer.cornerRadius = 18;
	self.view.layer.borderWidth = 1.5;
	self.view.layer.borderColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:0.85].CGColor;
	self.view.clipsToBounds = YES;

	UILabel *title = [[UILabel alloc] init];
	title.text = DemoLoc(@"محرر ديمو");
	title.textColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	title.font = [UIFont boldSystemFontOfSize:18];
	title.textAlignment = NSTextAlignmentCenter;
	title.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:title];

	UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
	[close setTitle:DemoLoc(@"إغلاق") forState:UIControlStateNormal];
	close.titleLabel.font = [UIFont systemFontOfSize:15];
	[close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	// v2.28: the title-row buttons used to be bare text on the
	// dark menu — no fill, and a tap target barely bigger than
	// the glyphs. Same dark fill (white 0.12) as the other
	// secondary buttons, same 8pt radius, and insets so the
	// target is a real button, not just the letters. No white
	// stroke anywhere (v2.10 rule) — fill only.
	close.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	close.layer.cornerRadius = 8;
	close.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
	[close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
	close.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:close];

	// v2.27: the encrypted-mode toggle, leading side of the
	// title row, mirroring "إغلاق" on the trailing side.
	// v2.28: same dark fill + 8pt radius + insets as "إغلاق",
	// so the two title controls match. The ON state is a green
	// fill with black text (set in updateEncryptedUI); the
	// label itself never changes.
	self.encryptedToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.encryptedToggleButton setTitle:DemoLoc(@"مشفّر") forState:UIControlStateNormal];
	self.encryptedToggleButton.titleLabel.font = [UIFont systemFontOfSize:15];
	[self.encryptedToggleButton setTitleColor:[UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0] forState:UIControlStateNormal];
	self.encryptedToggleButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	self.encryptedToggleButton.layer.cornerRadius = 8;
	self.encryptedToggleButton.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
	[self.encryptedToggleButton addTarget:self action:@selector(encryptedToggleTapped) forControlEvents:UIControlEventTouchUpInside];
	self.encryptedToggleButton.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.encryptedToggleButton];

	// v2.32 feature 9: "تلقائي" is the 5th segment (index 4 =
	// DemoEditorValueTypeAuto), so selectedType maps straight onto it.
	self.typeSeg = [[UISegmentedControl alloc] initWithItems:@[DemoLoc(@"صحيح"), DemoLoc(@"كبير"), DemoLoc(@"فلوت"), DemoLoc(@"دبل"), DemoLoc(@"تلقائي")]];
	self.typeSeg.selectedSegmentIndex = 0;
	// v2.28: the selected segment is green with black text, so
	// it matches the green primary buttons. The unselected
	// segments keep their default look on purpose — white text
	// over the default light pill would be unreadable.
	self.typeSeg.selectedSegmentTintColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	[self.typeSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor blackColor]} forState:UIControlStateSelected];
	self.typeSeg.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.typeSeg];

	self.valueField = [[UITextField alloc] init];
	self.valueField.placeholder = DemoLoc(@"اكتب الرقم هنا");
	self.valueField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
	// v2.28: borderStyle None + our own 8pt radius, so the
	// field has exactly one border: the green focus ring set
	// in textFieldDidBeginEditing (never a white stroke, v2.10
	// rule). Clear button while editing, no autocorrect on a
	// numbers field, Search return key.
	self.valueField.borderStyle = UITextBorderStyleNone;
	self.valueField.layer.cornerRadius = 8;
	self.valueField.clearButtonMode = UITextFieldViewModeWhileEditing;
	self.valueField.autocorrectionType = UITextAutocorrectionTypeNo;
	self.valueField.spellCheckingType = UITextSpellCheckingTypeNo;
	self.valueField.returnKeyType = UIReturnKeySearch;
	self.valueField.backgroundColor = [UIColor whiteColor];
	self.valueField.textColor = [UIColor blackColor];
	self.valueField.delegate = self;
	self.valueField.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.valueField];

	self.searchButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.searchButton setTitle:DemoLoc(@"بحث") forState:UIControlStateNormal];
	self.searchButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
	[self.searchButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
	self.searchButton.backgroundColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	self.searchButton.layer.cornerRadius = 8;
	[self.searchButton addTarget:self action:@selector(searchTapped) forControlEvents:UIControlEventTouchUpInside];
	self.searchButton.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.searchButton];

	self.refineButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.refineButton setTitle:DemoLoc(@"تضييق") forState:UIControlStateNormal];
	self.refineButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
	[self.refineButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	self.refineButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.2];
	self.refineButton.layer.cornerRadius = 8;
	[self.refineButton addTarget:self action:@selector(refineTapped) forControlEvents:UIControlEventTouchUpInside];
	self.refineButton.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.refineButton];

	// Fuzzy refine row: what happened to the value since the last
	// search. Only meaningful after an exact search seeded the list.
	NSArray<NSString *> *fuzzyTitles = @[DemoLoc(@"تغيّر"), DemoLoc(@"ما تغيّر"), DemoLoc(@"زاد"), DemoLoc(@"قلّ")];
	self.fuzzyRow = [[UIStackView alloc] init];
	self.fuzzyRow.axis = UILayoutConstraintAxisHorizontal;
	self.fuzzyRow.distribution = UIStackViewDistributionFillEqually;
	self.fuzzyRow.spacing = 6;
	self.fuzzyRow.translatesAutoresizingMaskIntoConstraints = NO;
	for (NSInteger i = 0; i < (NSInteger)fuzzyTitles.count; i++) {
		UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
		[b setTitle:fuzzyTitles[i] forState:UIControlStateNormal];
		b.titleLabel.font = [UIFont systemFontOfSize:14];
		[b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
		b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
		b.layer.cornerRadius = 8;
		b.tag = i;
		[b addTarget:self action:@selector(fuzzyTapped:) forControlEvents:UIControlEventTouchUpInside];
		[self.fuzzyRow addArrangedSubview:b];
	}
	[self.view addSubview:self.fuzzyRow];

	self.statusLabel = [[UILabel alloc] init];
	self.statusLabel.text = DemoLoc(@"اكتب الرقم ودوس بحث.");
	self.statusLabel.textColor = [UIColor lightGrayColor];
	self.statusLabel.font = [UIFont systemFontOfSize:13];
	// v2.28: capped at 2 lines. Uncapped, a long status (the
	// old truncated-snapshot message ran to 4 lines) pushed
	// the tabs and the results table down — in landscape the
	// table lost the height the 2.22 fix had won back.
	self.statusLabel.numberOfLines = 2;
	self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.statusLabel];

	self.tabSeg = [[UISegmentedControl alloc] initWithItems:@[DemoLoc(@"بحث"), DemoLoc(@"المحفوظات")]];
	self.tabSeg.selectedSegmentIndex = 0;
	// v2.28: same green selected segment as the type picker.
	self.tabSeg.selectedSegmentTintColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	[self.tabSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor blackColor]} forState:UIControlStateSelected];
	[self.tabSeg addTarget:self action:@selector(tabChanged) forControlEvents:UIControlEventValueChanged];
	self.tabSeg.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.tabSeg];

	self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
	self.tableView.backgroundColor = [UIColor clearColor];
	self.tableView.dataSource = self;
	self.tableView.delegate = self;
	self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.tableView];

	// v2.28: the fuzzy row's height lives in a property so
	// encrypted mode can collapse it to 0 (see
	// updateEncryptedUI) — hidden=YES alone does NOT collapse
	// it: the 34pt height constraint stays active and leaves
	// a dead gap that eats the results table in landscape.
	self.fuzzyHeightConstraint = [self.fuzzyRow.heightAnchor constraintEqualToConstant:34];

	[NSLayoutConstraint activateConstraints:@[
		[title.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:12],
		[title.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
		[close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
		[close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		[self.encryptedToggleButton.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
		[self.encryptedToggleButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.typeSeg.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12],
		[self.typeSeg.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.typeSeg.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		[self.valueField.topAnchor constraintEqualToAnchor:self.typeSeg.bottomAnchor constant:8],
		[self.valueField.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.valueField.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		[self.valueField.heightAnchor constraintEqualToConstant:36],
		[self.searchButton.topAnchor constraintEqualToAnchor:self.valueField.bottomAnchor constant:8],
		[self.searchButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.searchButton.trailingAnchor constraintEqualToAnchor:self.refineButton.leadingAnchor constant:-8],
		[self.searchButton.heightAnchor constraintEqualToConstant:40],
		[self.refineButton.topAnchor constraintEqualToAnchor:self.valueField.bottomAnchor constant:8],
		[self.refineButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		// v2.28: the two buttons used to be 0.48 / 0.44 of the
		// menu width — visibly uneven. Equal widths with one
		// 8pt gap between them, matching the 8pt rhythm below.
		[self.refineButton.widthAnchor constraintEqualToAnchor:self.searchButton.widthAnchor],
		[self.refineButton.heightAnchor constraintEqualToConstant:40],
		[self.fuzzyRow.topAnchor constraintEqualToAnchor:self.searchButton.bottomAnchor constant:8],
		[self.fuzzyRow.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.fuzzyRow.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		self.fuzzyHeightConstraint,
		[self.statusLabel.topAnchor constraintEqualToAnchor:self.fuzzyRow.bottomAnchor constant:8],
		[self.statusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.statusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		[self.tabSeg.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:8],
		[self.tabSeg.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
		[self.tabSeg.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
		[self.tableView.topAnchor constraintEqualToAnchor:self.tabSeg.bottomAnchor constant:8],
	[self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:0],
	[self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:0],
	[self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:0],
	]];

	// v2.26: the inline edit panel. It replaces the
	// UIAlertController edit sheet entirely (see the interface
	// note): it is a plain subview of the menu's own view, and
	// its field is built exactly like valueField above — the
	// one field that accepts typing on every phone test — so
	// it types. It covers the whole menu (opaque, so the search
	// controls behind it do not bleed through) and is
	// top-anchored, so the field and both button rows stay
	// above the landscape keyboard. Hidden until a result row
	// is tapped.
	self.editPanel = [[UIView alloc] init];
	// v2.28: near-black (white 0.06) instead of pure black —
	// the menu behind it is black at 0.92, so the panel used
	// to read as a pasted pure-black slab. Still fully opaque,
	// so the search controls behind it do not bleed through.
	self.editPanel.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1.0];
	self.editPanel.layer.cornerRadius = 18;
	self.editPanel.layer.borderWidth = 1.5;
	self.editPanel.layer.borderColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:0.85].CGColor;
	self.editPanel.clipsToBounds = YES;
	self.editPanel.hidden = YES;
	self.editPanel.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:self.editPanel];

	UILabel *editTitle = [[UILabel alloc] init];
	editTitle.text = DemoLoc(@"تعديل القيمة");
	editTitle.textColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	editTitle.font = [UIFont boldSystemFontOfSize:18];
	editTitle.textAlignment = NSTextAlignmentCenter;
	editTitle.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:editTitle];

	self.editAddressLabel = [[UILabel alloc] init];
	self.editAddressLabel.textColor = [UIColor whiteColor];
	self.editAddressLabel.font = [UIFont systemFontOfSize:15];
	self.editAddressLabel.textAlignment = NSTextAlignmentCenter;
	self.editAddressLabel.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:self.editAddressLabel];

	self.editStatusLabel = [[UILabel alloc] init];
	self.editStatusLabel.textColor = [UIColor lightGrayColor];
	self.editStatusLabel.font = [UIFont systemFontOfSize:13];
	// v2.28: capped at 2 lines like the menu status — a long
	// message used to push the field and both button rows
	// down toward the landscape keyboard.
	self.editStatusLabel.numberOfLines = 2;
	self.editStatusLabel.textAlignment = NSTextAlignmentCenter;
	self.editStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:self.editStatusLabel];

	// Same construction as valueField: plain UITextField,
	// white background, black text, numbers keyboard, delegate
	// self. That field types on his phone every day; this one
	// is built the same way, in the same view, in the same
	// window, so it types too.
	self.editField = [[UITextField alloc] init];
	self.editField.placeholder = DemoLoc(@"اكتب الرقم هنا");
	self.editField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
	// v2.28: same treatment as valueField — borderStyle None
	// with our own 8pt radius (one border only: the green
	// focus ring), clear button while editing, no autocorrect,
	// Done return key.
	self.editField.borderStyle = UITextBorderStyleNone;
	self.editField.layer.cornerRadius = 8;
	self.editField.clearButtonMode = UITextFieldViewModeWhileEditing;
	self.editField.autocorrectionType = UITextAutocorrectionTypeNo;
	self.editField.spellCheckingType = UITextSpellCheckingTypeNo;
	self.editField.returnKeyType = UIReturnKeyDone;
	self.editField.backgroundColor = [UIColor whiteColor];
	self.editField.textColor = [UIColor blackColor];
	self.editField.delegate = self;
	self.editField.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:self.editField];

	self.editApplyButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.editApplyButton setTitle:DemoLoc(@"تعديل") forState:UIControlStateNormal];
	self.editApplyButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
	[self.editApplyButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
	self.editApplyButton.backgroundColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	self.editApplyButton.layer.cornerRadius = 8;
	[self.editApplyButton addTarget:self action:@selector(editApplyTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editApplyButton.translatesAutoresizingMaskIntoConstraints = NO;

	self.editFreezeButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.editFreezeButton setTitle:DemoLoc(@"تثبيت القيمة") forState:UIControlStateNormal];
	self.editFreezeButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[self.editFreezeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	self.editFreezeButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.2];
	self.editFreezeButton.layer.cornerRadius = 8;
	[self.editFreezeButton addTarget:self action:@selector(editFreezeTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editFreezeButton.translatesAutoresizingMaskIntoConstraints = NO;

	UIStackView *editRow1 = [[UIStackView alloc] initWithArrangedSubviews:@[self.editApplyButton, self.editFreezeButton]];
	editRow1.axis = UILayoutConstraintAxisHorizontal;
	editRow1.distribution = UIStackViewDistributionFillEqually;
	editRow1.spacing = 8;
	editRow1.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:editRow1];

	self.editSaveButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.editSaveButton setTitle:DemoLoc(@"حفظ") forState:UIControlStateNormal];
	self.editSaveButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[self.editSaveButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	self.editSaveButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	self.editSaveButton.layer.cornerRadius = 8;
	[self.editSaveButton addTarget:self action:@selector(editSaveTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editSaveButton.translatesAutoresizingMaskIntoConstraints = NO;

	self.editRemoveButton = [UIButton buttonWithType:UIButtonTypeSystem];
	// v2.28: was a 17-character title at 14pt — in the
	// 3-equal second row (~114pt per button in portrait) it
	// truncated. "حذف" fits, and the saved context is obvious
	// already.
	[self.editRemoveButton setTitle:DemoLoc(@"حذف") forState:UIControlStateNormal];
	self.editRemoveButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[self.editRemoveButton setTitleColor:[UIColor colorWithRed:1.0 green:0.35 blue:0.3 alpha:1.0] forState:UIControlStateNormal];
	self.editRemoveButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	self.editRemoveButton.layer.cornerRadius = 8;
	[self.editRemoveButton addTarget:self action:@selector(editRemoveTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editRemoveButton.translatesAutoresizingMaskIntoConstraints = NO;

	UIButton *editBackButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[editBackButton setTitle:DemoLoc(@"رجوع") forState:UIControlStateNormal];
	editBackButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[editBackButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	editBackButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	editBackButton.layer.cornerRadius = 8;
	[editBackButton addTarget:self action:@selector(editBackTapped) forControlEvents:UIControlEventTouchUpInside];
	editBackButton.translatesAutoresizingMaskIntoConstraints = NO;

	UIStackView *editRow2 = [[UIStackView alloc] initWithArrangedSubviews:@[self.editSaveButton, self.editRemoveButton, editBackButton]];
	editRow2.axis = UILayoutConstraintAxisHorizontal;
	editRow2.distribution = UIStackViewDistributionFillEqually;
	editRow2.spacing = 8;
	editRow2.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:editRow2];

	// v2.32 feature 7 (watch) + feature 8 (restore): the third
	// row of the edit panel. Watch toggles the live on-screen
	// value for the row being edited; restore copies the
	// pre-edit backup back over the game's save files.
	self.editWatchButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.editWatchButton setTitle:DemoLoc(@"مراقبة القيمة") forState:UIControlStateNormal];
	self.editWatchButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[self.editWatchButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	self.editWatchButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	self.editWatchButton.layer.cornerRadius = 8;
	[self.editWatchButton addTarget:self action:@selector(editWatchTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editWatchButton.translatesAutoresizingMaskIntoConstraints = NO;

	self.editRestoreButton = [UIButton buttonWithType:UIButtonTypeSystem];
	[self.editRestoreButton setTitle:DemoLoc(@"استرجاع النسخة") forState:UIControlStateNormal];
	self.editRestoreButton.titleLabel.font = [UIFont systemFontOfSize:16];
	[self.editRestoreButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
	self.editRestoreButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
	self.editRestoreButton.layer.cornerRadius = 8;
	[self.editRestoreButton addTarget:self action:@selector(editRestoreTapped) forControlEvents:UIControlEventTouchUpInside];
	self.editRestoreButton.translatesAutoresizingMaskIntoConstraints = NO;

	UIStackView *editRow3 = [[UIStackView alloc] initWithArrangedSubviews:@[self.editWatchButton, self.editRestoreButton]];
	editRow3.axis = UILayoutConstraintAxisHorizontal;
	editRow3.distribution = UIStackViewDistributionFillEqually;
	editRow3.spacing = 8;
	editRow3.translatesAutoresizingMaskIntoConstraints = NO;
	[self.editPanel addSubview:editRow3];

	[NSLayoutConstraint activateConstraints:@[
		[self.editPanel.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:0],
		[self.editPanel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:0],
		[self.editPanel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:0],
		[self.editPanel.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:0],
		[editTitle.topAnchor constraintEqualToAnchor:self.editPanel.topAnchor constant:12],
		[editTitle.centerXAnchor constraintEqualToAnchor:self.editPanel.centerXAnchor],
		[self.editAddressLabel.topAnchor constraintEqualToAnchor:editTitle.bottomAnchor constant:6],
		[self.editAddressLabel.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[self.editAddressLabel.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[self.editStatusLabel.topAnchor constraintEqualToAnchor:self.editAddressLabel.bottomAnchor constant:6],
		[self.editStatusLabel.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[self.editStatusLabel.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[self.editField.topAnchor constraintEqualToAnchor:self.editStatusLabel.bottomAnchor constant:8],
		[self.editField.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[self.editField.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[self.editField.heightAnchor constraintEqualToConstant:36],
		[editRow1.topAnchor constraintEqualToAnchor:self.editField.bottomAnchor constant:8],
		[editRow1.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[editRow1.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[editRow1.heightAnchor constraintEqualToConstant:40],
		[editRow2.topAnchor constraintEqualToAnchor:editRow1.bottomAnchor constant:8],
		[editRow2.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[editRow2.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[editRow2.heightAnchor constraintEqualToConstant:40],
		[editRow3.topAnchor constraintEqualToAnchor:editRow2.bottomAnchor constant:8],
		[editRow3.leadingAnchor constraintEqualToAnchor:self.editPanel.leadingAnchor constant:12],
		[editRow3.trailingAnchor constraintEqualToAnchor:self.editPanel.trailingAnchor constant:-12],
		[editRow3.heightAnchor constraintEqualToConstant:40],
	]];

	// v2.32 feature 6: if the launch auto-apply already ran,
	// say what it did — instead of the default line.
	[self setStatus:[self defaultStatusText]];
}

- (DemoEditorValueType)selectedType {
	return (DemoEditorValueType)self.typeSeg.selectedSegmentIndex;
}

- (NSArray<DemoEditorResult *> *)currentList {
	// v2.17: the list ivar was once seen holding a non-array
	// object (crash log 2026-11-28: -[OS_xpc_array count] on the
	// first menu open) — sending count to it aborts the game.
	// Never hand the table a non-array: replace a corrupt ivar
	// with an empty array (self-healing) and return an empty list.
	DemoEditor *engine = [DemoEditor shared];
	BOOL useSaved = (self.tabSeg.selectedSegmentIndex == 1);
	NSArray *list = useSaved ? engine.saved : engine.results;
	if (![list isKindOfClass:[NSArray class]]) {
		if (useSaved) {
			engine.saved = [NSMutableArray array];
		} else {
			engine.results = [NSMutableArray array];
		}
		return @[];
	}
	return list;
}

- (DemoEditorResult *)resultAtIndex:(NSInteger)index {
	NSArray<DemoEditorResult *> *list = [self currentList];
	if (index < 0 || index >= (NSInteger)list.count) {
		return nil;
	}
	// v2.19: never hand the table a non-DemoEditorResult element. If a
	// list ever holds a foreign object again, show an empty row
	// instead of aborting the game on `result.address`.
	id obj = list[index];
	if (![obj isKindOfClass:[DemoEditorResult class]]) {
		return nil;
	}
	return obj;
}

- (void)refreshTable {
	[self.tableView reloadData];
}

- (void)setStatus:(NSString *)text {
	self.statusLabel.text = text;
}

// v2.32 feature 6: the menu's default status line. When the
// launch auto-apply has run, it reports what it did (and how
// many values it had to skip); otherwise the plain prompt.
// Used on first open and on tab switches, so the message is
// still there even if the menu opened before the delayed
// auto-apply ran.
- (NSString *)defaultStatusText {
	DemoEditor *engine = [DemoEditor shared];
	if (engine.autoApplyApplied > 0 || engine.autoApplySkipped > 0) {
		if (engine.autoApplySkipped > 0) {
			return [NSString stringWithFormat:DemoLoc(@"تم تطبيق %lu قيمة محفوظة تلقائياً، وتخطّينا %lu (ما نگدر نلگي مكانها بهالتشغيلة)."), (unsigned long)engine.autoApplyApplied, (unsigned long)engine.autoApplySkipped];
		}
		return [NSString stringWithFormat:DemoLoc(@"تم تطبيق %lu قيمة محفوظة تلقائياً."), (unsigned long)engine.autoApplyApplied];
	}
	return DemoLoc(@"اكتب الرقم ودوس بحث.");
}

// MARK: v2.32 feature 10 — live results refresh
//
// While the menu is open, every ~2.5s each VISIBLE row re-reads
// its value and updates its text in place. No reloadData: a
// reload would rebuild the list, jump the scroll position and
// drop the selection. Only the rows on screen are touched (a
// full list can hold 100k rows — re-reading all of them every
// tick would stall the game). result.bits is deliberately NOT
// updated here: it is the fuzzy-refine baseline (the value at
// find / last refine), and moving it every tick would break
// "تغيّر / ما تغيّر". The timer runs only while the menu is
// visible — the overlay starts it in showMenu and stops it in
// hideMenu — and the tick itself stops it if the menu went away
// without hideMenu being called.
- (void)startLiveRefresh {
	[self stopLiveRefresh];
	self.liveRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:kDemoEditorLiveRefreshInterval
															 target:self
														   selector:@selector(liveRefreshTick)
														   userInfo:nil
															repeats:YES];
}

- (void)stopLiveRefresh {
	[self.liveRefreshTimer invalidate];
	self.liveRefreshTimer = nil;
}

- (void)liveRefreshTick {
	if (self.view.window == nil || self.view.hidden || self.editPanel.hidden == NO) {
		// The edit panel covers the table while it is open, so
		// there is nothing visible to refresh — and the tick
		// must never fight the user typing in the panel's field.
		// The menu itself is gone: stop the timer outright.
		if (self.view.window == nil || self.view.hidden) {
			[self stopLiveRefresh];
		}
		return;
	}
	DemoEditor *engine = [DemoEditor shared];
	for (NSIndexPath *indexPath in [self.tableView indexPathsForVisibleRows]) {
		DemoEditorResult *result = [self resultAtIndex:indexPath.row];
		if (result == nil) {
			continue;
		}
		UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
		if (cell == nil) {
			continue;
		}
		uint64_t now = 0;
		BOOL readable = [engine readBitsAt:result.address type:result.type bitsOut:&now];
		uint64_t displayed = readable ? DemoEditorDisplayedBitsForStored(now, result.transform, result.transformParam, result.type) : 0;
		NSString *valueText = readable ? DemoEditorStringForBits(displayed, result.type) : DemoLoc(@"؟");
		cell.textLabel.text = [NSString stringWithFormat:@"0x%llx  —  %@", (unsigned long long)result.address, valueText];
	}
}

- (void)closeTapped {
	[[DemoEditorOverlay shared] hideMenu];
}

- (void)tabChanged {
	// v2.28: the keyboard used to stay up over the results
	// when switching tabs, and the status line kept
	// describing the other tab ("النتائج: …" while looking at
	// the saved list). Dismiss the keyboard and re-sync the
	// status to the list now on screen. Programmatic
	// setSelectedSegmentIndex: (search/refine completions)
	// does NOT fire this action, so no loop.
	[self.valueField resignFirstResponder];
	[self refreshTable];
	NSUInteger count = [self currentList].count;
	if (self.tabSeg.selectedSegmentIndex == 1) {
		[self setStatus:(count > 0)
			? [NSString stringWithFormat:DemoLoc(@"المحفوظات: %lu قيمة محفوظة — دوس على وحدة وعدّلها."), (unsigned long)count]
			: DemoLoc(@"ما عندك شي محفوظ بعد — دوس على نتيجة ودوس حفظ.")];
		return;
	}
	if (self.encryptedMode) {
		[self updateEncryptedUI];
		return;
	}
	[self setStatus:(count > 0)
		? [NSString stringWithFormat:DemoLoc(@"النتائج: %lu — دوس على وحدة وعدّلها."), (unsigned long)count]
		: [self defaultStatusText]];
}

- (void)encryptedToggleTapped {
	self.encryptedMode = !self.encryptedMode;
	[self updateEncryptedUI];
}

- (void)updateEncryptedUI {
	DemoEditor *engine = [DemoEditor shared];
	// v2.28: the toggle label stays "مشفّر" — the FILL is the
	// state (green + black text = ON, dark + green text =
	// OFF). And the fuzzy row COLLAPSES (height 0), not just
	// hides: hidden=YES alone leaves its 34pt height
	// constraint active, a dead gap that shrank the results
	// table to under 2 rows in landscape.
	if (self.encryptedMode) {
		[self.encryptedToggleButton setTitle:DemoLoc(@"مشفّر") forState:UIControlStateNormal];
		[self.encryptedToggleButton setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
		self.encryptedToggleButton.backgroundColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
		self.valueField.placeholder = engine.snapshotValid
			? DemoLoc(@"القيمة الثانية — اكتب الرقم الجديد")
			: DemoLoc(@"القيمة الأولى — اكتب الرقم الحالي");
		[self.searchButton setTitle:DemoLoc(@"خذ لقطة") forState:UIControlStateNormal];
		[self.refineButton setTitle:DemoLoc(@"دوّر") forState:UIControlStateNormal];
		// "دوّر" stays disabled until a snapshot exists.
		self.refineButton.enabled = engine.snapshotValid;
		self.refineButton.alpha = engine.snapshotValid ? 1.0 : 0.4;
		self.fuzzyRow.hidden = YES;
		self.fuzzyHeightConstraint.constant = 0;
		[self setStatus:engine.snapshotValid
			? DemoLoc(@"تم أخذ اللقطة — غيّر الرقم باللعبة ودوس دوّر.")
			: DemoLoc(@"اكتب الرقم الحالي ودوس خذ لقطة، بعدين غيّره باللعبة.")];
	} else {
		[self.encryptedToggleButton setTitle:DemoLoc(@"مشفّر") forState:UIControlStateNormal];
		[self.encryptedToggleButton setTitleColor:[UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0] forState:UIControlStateNormal];
		self.encryptedToggleButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
		self.valueField.placeholder = DemoLoc(@"اكتب الرقم هنا");
		[self.searchButton setTitle:DemoLoc(@"بحث") forState:UIControlStateNormal];
		[self.refineButton setTitle:DemoLoc(@"تضييق") forState:UIControlStateNormal];
		self.refineButton.enabled = YES;
		self.refineButton.alpha = 1.0;
		self.fuzzyRow.hidden = NO;
		self.fuzzyHeightConstraint.constant = 34;
		// The snapshot is KEPT (it only gates the compare),
		// so turning the mode back on later resumes it.
		[self setStatus:DemoLoc(@"اكتب الرقم ودوس بحث.")];
	}
}

- (void)searchTapped {
	[self.valueField resignFirstResponder];
	DemoEditor *engine = [DemoEditor shared];
	if (self.encryptedMode) {
		[self setStatus:DemoLoc(@"جاري أخذ اللقطة…")];
		[engine takeEncryptedSnapshot:self.valueField.text type:[self selectedType] completion:^(BOOL success, BOOL truncated, NSString *error) {
			if (!success) {
				[self setStatus:error];
				return;
			}
			self.valueField.text = nil;
			self.valueField.placeholder = DemoLoc(@"القيمة الثانية — اكتب الرقم الجديد");
			self.refineButton.enabled = YES;
			self.refineButton.alpha = 1.0;
			if (truncated) {
				[self setStatus:DemoLoc(@"تم أخذ اللقطة، بس انقطعت (الذاكرة فوق 512 ميغا) — النتائج ممكن تكون ناقصة. غيّر الرقم ودوس دوّر.")];
			} else {
				[self setStatus:DemoLoc(@"تم أخذ اللقطة — غيّر الرقم باللعبة ودوس دوّر.")];
			}
			[self.tabSeg setSelectedSegmentIndex:0];
			[self refreshTable];
		}];
		return;
	}
	[self setStatus:DemoLoc(@"جاري البحث…")];
	[engine searchExact:self.valueField.text type:[self selectedType] completion:^(NSUInteger count, BOOL capped, NSString *error) {
		if (error != nil) {
			[self setStatus:error];
		} else {
			[self setStatus:[NSString stringWithFormat:DemoLoc(@"النتائج: %lu — غيّر الرقم باللعبة وبعدين دوس تضييق."), (unsigned long)count]];
		}
		[self.tabSeg setSelectedSegmentIndex:0];
		[self refreshTable];
	}];
}

- (void)refineTapped {
	[self.valueField resignFirstResponder];
	DemoEditor *engine = [DemoEditor shared];
	if (self.encryptedMode) {
		if (!engine.snapshotValid) {
			[self setStatus:DemoLoc(@"خذ لقطة أول شي.")];
			return;
		}
		[self setStatus:DemoLoc(@"جاري التدوير…")];
		[engine searchEncrypted:self.valueField.text completion:^(NSUInteger count, BOOL capped, NSString *error) {
			if (error != nil) {
				[self setStatus:error];
			} else {
				[self setStatus:[NSString stringWithFormat:DemoLoc(@"النتائج: %lu — دوس على وحدة وعدّلها."), (unsigned long)count]];
			}
			[self.tabSeg setSelectedSegmentIndex:0];
			[self refreshTable];
		}];
		return;
	}
	if ([engine safeResultsCount] == 0) {
		[self setStatus:DemoLoc(@"ما عندك نتائج — ابحث أول شي.")];
		return;
	}
	[self setStatus:DemoLoc(@"جاري التضييق…")];
	[engine refineExact:self.valueField.text completion:^(NSUInteger count, NSString *error) {
		if (error != nil) {
			[self setStatus:error];
		} else {
			[self setStatus:[NSString stringWithFormat:DemoLoc(@"النتائج: %lu — إذا بقى رقم واحد، دوس عليه وعدّله."), (unsigned long)count]];
		}
		[self refreshTable];
	}];
}

- (void)fuzzyTapped:(UIButton *)sender {
	// v2.28: dismiss the keyboard — search/refine already did,
	// but a fuzzy tap left it up over the bottom of the table.
	[self.valueField resignFirstResponder];
	DemoEditor *engine = [DemoEditor shared];
	if ([engine safeResultsCount] == 0) {
		[self setStatus:DemoLoc(@"ما عندك نتائج — ابحث أول شي.")];
		return;
	}
	[self setStatus:DemoLoc(@"جاري التضييق…")];
	[engine refineFuzzy:(DemoEditorRefineMode)sender.tag completion:^(NSUInteger count) {
		[self setStatus:[NSString stringWithFormat:DemoLoc(@"النتائج: %lu — إذا بقى رقم واحد، دوس عليه وعدّله."), (unsigned long)count]];
		[self refreshTable];
	}];
}

// MARK: Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
	return (NSInteger)[self currentList].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
	static NSString *cellId = @"DemoEditorCell";
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
	if (cell == nil) {
		cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellId];
		cell.backgroundColor = [UIColor clearColor];
		cell.textLabel.textColor = [UIColor whiteColor];
		cell.detailTextLabel.textColor = [UIColor lightGrayColor];
		// v2.28: explicit fonts on the menu's rhythm (15/13)
		// instead of the cell defaults (17/12).
		cell.textLabel.font = [UIFont systemFontOfSize:15];
		cell.detailTextLabel.font = [UIFont systemFontOfSize:13];
	}
	DemoEditorResult *result = [self resultAtIndex:indexPath.row];
	if (result == nil) {
		cell.textLabel.text = @"";
		cell.detailTextLabel.text = @"";
		return cell;
	}
	DemoEditor *engine = [DemoEditor shared];
	uint64_t now = 0;
	BOOL readable = [engine readBitsAt:result.address type:result.type bitsOut:&now];
	// v2.27: show the DISPLAYED value, not the stored bits —
	// for an encrypted result the stored bits are the XORed /
	// multiplied form, not the number the player sees.
	uint64_t displayed = readable ? DemoEditorDisplayedBitsForStored(now, result.transform, result.transformParam, result.type) : 0;
	NSString *valueText = readable ? DemoEditorStringForBits(displayed, result.type) : DemoLoc(@"؟");
	cell.textLabel.text = [NSString stringWithFormat:@"0x%llx  —  %@", (unsigned long long)result.address, valueText];
	NSString *frozenMark = result.frozen ? DemoLoc(@"مثبّت • ") : @"";
	// v2.28: the subtitle used to be empty for every
	// unfrozen, unlabelled result — an empty second line on
	// every row. Fall back to the value type, so each row
	// always says something useful.
	NSString *label = (result.label != nil && result.label.length > 0) ? result.label : DemoEditorTypeName(result.type);
	cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@", frozenMark, label];
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	DemoEditorResult *result = [self resultAtIndex:indexPath.row];
	if (result == nil) {
		return;
	}
	BOOL isSavedTab = (self.tabSeg.selectedSegmentIndex == 1);
	[self showEditPanelForResult:result isSavedTab:isSavedTab];
}

/// v2.26: the inline edit panel. A result row tap opens this
/// panel INSIDE the menu — no UIAlertController, no presenter,
/// no key-window walk. Two alert generations proved on device
/// (2.24, 2.25; video 2026-11-28 07:10 on 2.25) that an
/// alert's field never accepts typing in this game: caret
/// blinking, keyboard up, digits inserting nothing, prefill
/// never landing — even presented from the live key window
/// with a completion backstop. The menu's own valueField
/// types fine every day, so the panel's field is built
/// exactly like it, in the same view, in the same window.
- (void)showEditPanelForResult:(DemoEditorResult *)result isSavedTab:(BOOL)isSavedTab {
	DemoEditor *engine = [DemoEditor shared];
	self.editingResult = result;
	self.editingIsSavedTab = isSavedTab;

	self.editAddressLabel.text = [NSString stringWithFormat:@"0x%llx  •  %@", (unsigned long long)result.address, DemoEditorTypeName(result.type)];

	// Fresh read at tap time. Never fake a value: an
	// unreadable address gets the honest placeholder and a
	// disabled تعديل button, not a silent "0".
	uint64_t now = 0;
	BOOL readable = [engine readBitsAt:result.address type:result.type bitsOut:&now];
	if (readable) {
		// v2.27: prefill the DISPLAYED value (see cellForRow).
		uint64_t displayed = DemoEditorDisplayedBitsForStored(now, result.transform, result.transformParam, result.type);
		self.editField.text = DemoEditorStringForBits(displayed, result.type);
		// v2.28: the placeholder used to be nil here, so
		// clearing the field left it with no hint at all. A
		// placeholder only shows while the field is empty.
		self.editField.placeholder = DemoLoc(@"اكتب الرقم الجديد");
		self.editApplyButton.enabled = YES;
		self.editApplyButton.alpha = 1.0;
	} else {
		self.editField.text = nil;
		self.editField.placeholder = DemoLoc(@"ما گدرت أقرأ القيمة");
		self.editApplyButton.enabled = NO;
		self.editApplyButton.alpha = 0.4;
	}

	[self.editFreezeButton setTitle:(result.frozen ? DemoLoc(@"إلغاء التثبيت") : DemoLoc(@"تثبيت القيمة")) forState:UIControlStateNormal];
	// v2.32 feature 7: the watch button shows the state for
	// THIS row — "إيقاف المراقبة" while it is the watched one.
	[self.editWatchButton setTitle:([[DemoEditorOverlay shared] isWatchingResult:result] ? DemoLoc(@"إيقاف المراقبة") : DemoLoc(@"مراقبة القيمة")) forState:UIControlStateNormal];
	if (isSavedTab) {
		// v2.28: was a 21-character title — ~158pt at 16pt
		// in a ~114pt third of the row, so it truncated.
		[self.editSaveButton setTitle:DemoLoc(@"كتابة القيمة") forState:UIControlStateNormal];
		self.editRemoveButton.hidden = NO;
	} else {
		[self.editSaveButton setTitle:DemoLoc(@"حفظ") forState:UIControlStateNormal];
		self.editRemoveButton.hidden = YES;
	}
	self.editStatusLabel.text = @"";
	self.editPanel.hidden = NO;
	// The panel's field is a plain subview of the menu's own
	// view — the same responder chain as valueField — so the
	// keyboard comes up for it and typed keys land in it.
	[self.editField becomeFirstResponder];
}

- (void)hideEditPanel {
	[self.editField resignFirstResponder];
	self.editPanel.hidden = YES;
	self.editingResult = nil;
}

// The panel's status line is the one the user sees while
// editing; mirror it onto the menu's own status line too,
// so the last message is still there when the panel closes.
- (void)setEditStatus:(NSString *)text {
	self.editStatusLabel.text = text;
	[self setStatus:text];
}

// Edit / freeze / save logic, unchanged from the old alert
// handlers — only the trigger moved from the alert's buttons
// to the panel's buttons.
- (void)editApplyTapped {
	DemoEditorResult *result = self.editingResult;
	if (result == nil) {
		return;
	}
	DemoEditor *engine = [DemoEditor shared];
	NSString *text = self.editField.text;
	uint64_t displayedBits = 0;
	if (!DemoEditorParseBits(text, result.type, &displayedBits)) {
		[self setEditStatus:DemoLoc(@"الرقم مو صحيح — اكتب رقم يناسب النوع.")];
		return;
	}
	// v2.27: the typed value is the DISPLAYED value — convert
	// it back to STORED bits before writing. If the conversion
	// is impossible (Multiply with an underivable K), do NOT
	// write: freezing still works, editing does not.
	uint64_t storedBits = 0;
	if (!DemoEditorStoredBitsForDisplayed(displayedBits, result.transform, result.transformParam, result.type, &storedBits)) {
		[self setEditStatus:DemoLoc(@"هاي القيمة مشفّرة بطريقة ما نگدر نعدّلها — بس نگدر نثبّتها.")];
		return;
	}
	// v2.32 feature 8: back up the game's save BEFORE the
	// first edit of the session lands. The message is shown
	// alongside the edit result (nil when the backup already
	// ran this session — once only).
	NSString *backupMessage = [engine backupSaveIfNeeded];
	if ([engine writeBits:storedBits at:result.address type:result.type]) {
		result.bits = storedBits;
		if (backupMessage != nil) {
			[self setEditStatus:[NSString stringWithFormat:DemoLoc(@"%@ تم التعديل."), backupMessage]];
		} else {
			[self setEditStatus:DemoLoc(@"تم التعديل.")];
		}
	} else {
		[self setEditStatus:DemoLoc(@"ما قدرت أعدّل هاي القيمة — اللعبة حامية هاي الذاكرة.")];
	}
	[self refreshTable];
}

- (void)editFreezeTapped {
	DemoEditorResult *result = self.editingResult;
	if (result == nil) {
		return;
	}
	DemoEditor *engine = [DemoEditor shared];
	[engine setFrozen:!result.frozen forResult:result];
	[self setEditStatus:result.frozen ? DemoLoc(@"القيمة مثبّتة — راح تبقى مثل ما هي.") : DemoLoc(@"تم إلغاء التثبيت.")];
	[self.editFreezeButton setTitle:(result.frozen ? DemoLoc(@"إلغاء التثبيت") : DemoLoc(@"تثبيت القيمة")) forState:UIControlStateNormal];
	[self refreshTable];
}

- (void)editSaveTapped {
	DemoEditorResult *result = self.editingResult;
	if (result == nil) {
		return;
	}
	DemoEditor *engine = [DemoEditor shared];
	if (self.editingIsSavedTab) {
		// v2.32 feature 8: writing a saved value back is an
		// edit too — back up first, same as editApplyTapped.
		NSString *backupMessage = [engine backupSaveIfNeeded];
		[engine applySaved:result];
		if (backupMessage != nil) {
			[self setEditStatus:[NSString stringWithFormat:DemoLoc(@"%@ انكتبت القيمة المحفوظة."), backupMessage]];
		} else {
			[self setEditStatus:DemoLoc(@"انكتبت القيمة المحفوظة.")];
		}
	} else {
		[engine saveResult:result];
		[self setEditStatus:DemoLoc(@"انحفظت بقائمة المحفوظات.")];
	}
	[self refreshTable];
}

// v2.32 feature 7: toggle watching this row's value — the
// overlay shows it live on screen while the game runs. The
// panel stays open, so the button can stop it again.
- (void)editWatchTapped {
	DemoEditorResult *result = self.editingResult;
	if (result == nil) {
		return;
	}
	DemoEditorOverlay *overlay = [DemoEditorOverlay shared];
	if ([overlay isWatchingResult:result]) {
		[overlay stopWatching];
		[self.editWatchButton setTitle:DemoLoc(@"مراقبة القيمة") forState:UIControlStateNormal];
		[self setEditStatus:DemoLoc(@"تم إيقاف المراقبة.")];
	} else {
		[overlay startWatchingResult:result];
		[self.editWatchButton setTitle:DemoLoc(@"إيقاف المراقبة") forState:UIControlStateNormal];
		[self setEditStatus:DemoLoc(@"جاي أراقب القيمة — تطلع فوك الشاشة وتتحدث كل ثانية.")];
	}
}

// v2.32 feature 8: one tap copies the pre-edit backup back
// over the game's live save files.
- (void)editRestoreTapped {
	[self.editRestoreButton setTitle:DemoLoc(@"جاري الاسترجاع…") forState:UIControlStateNormal];
	self.editRestoreButton.enabled = NO;
	[[DemoEditor shared] restoreBackupWithCompletion:^(BOOL success, NSString *message) {
		(void)success;
		[self setEditStatus:message];
		[self.editRestoreButton setTitle:DemoLoc(@"استرجاع النسخة") forState:UIControlStateNormal];
		self.editRestoreButton.enabled = YES;
	}];
}

- (void)editRemoveTapped {
	DemoEditorResult *result = self.editingResult;
	if (result == nil) {
		return;
	}
	[[DemoEditor shared] removeSaved:result];
	// The result is gone — close the panel instead of
	// leaving it pointing at a deleted row.
	[self hideEditPanel];
	[self refreshTable];
}

- (void)editBackTapped {
	[self hideEditPanel];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
	[textField resignFirstResponder];
	return YES;
}

// v2.28: the focused field gets a green ring — the only
// border in the menu, and it is never white (v2.10 rule).
// Both fields start with no border (borderStyle None,
// borderWidth 0), so the ring is the whole focus state.
- (void)textFieldDidBeginEditing:(UITextField *)textField {
	textField.layer.borderWidth = 2.0;
	textField.layer.borderColor = [[UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0] CGColor];
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
	textField.layer.borderWidth = 0.0;
}

@end

// MARK: - DemoEditorIconView (the floating button)

/// The chosen simple Demo Editor icon, embedded as base64 because
/// the injected dylib has no bundle of its own.
@interface DemoEditorIconView : UIView
@end

/// Demo Editor icon PNG, base64.
static NSString * const DemoEditorIconBase64 =
	@"iVBORw0KGgoAAAANSUhEUgAAAgAAAAIACAIAAAB7GkOtAAEAAElEQVR42uz9d5xdZ3YdiK61v3PuvVW37q1cyBkgQIA5NMkOVDfb"
	@"zQ7qVgfJSt3Ktp9nbPnnN+M8z7beyJY9lm2N5Ge/cZhxlMeSWq1WK1itzpFshmYmSIDIGZXTTed8e88f3zm3CgAjiFTA2b+WCBYL"
	@"N5zznR3XXosorLA3YSTDH8ysuBrX+G0q7lFhb9KkuASFvRkLPqXwLIUVVlhhhV0rFUlhhRVWVACF3UAuMny1IgYUVlgRAAor0uTC"
	@"CiussMIKK6ywwgorrLDCCivs9e0abRFcKtBhgYorrLDCLpODug4ci7vGL/ENfsKKy1VYYYXdiAGg8P5FAHgz37qIfIUVVlhhhd2I"
	@"gb+wwt7WkVvpD0nR3y/sOvP+xZEurCjACyussMIKKyqAwgq7bBn3dZNuF4C3wi7iwETFQS+ssMIKu9Hs6rvQooNU2FXPJAor7Ea2"
	@"gguosMIKK6ywIoUvrLDr4kl5++9VPNqFFVbY9emLi4tQWGHBihZQYYUVVlhhhRVW2LVUqVwfxUpRcl3L5orjVVhhhRWP541pUhyy"
	@"wgqvVFhh130pVjxFhV2jd/9NvtqletPikS4cRRFLrp8KoLCr8pgVD3Zhb8aKpf0iiK34vGxFOLsisS3s+j5jV/Hdmdt1dkPdNXW2"
	@"Cu9fWGHF6b0Gv8v1SkHGt3MbVsTlKGjWCysCQHH4CyuSoMIKW/En+Vo4zMUDdd3YDTEELtKfwop0pLDCCrtRcrTCiqNSWGFvaK64"
	@"BIUVVpQChRVWWGGFFVZYYUXRXVhhxeEp7Hq3YhO4sMIKK6ywy59AFcldYYUV5U5hhV1bEaU464XvKKywwooAUNiNUvYVQbq4uYXJ"
	@"Sj/Hl+R1LuGm2JXPf6/ljLtYwSvKr+JKXsthNSrudGGF3WhWBObCghWLYCs7gBdWWGHFs3/xn3mlXNYbIWe5br7pqzKwXsS3K5gs"
	@"CyvsslqxB1BYYYUVVlhhhRVWWGGFFVZYYZfclveIi1nRNXuPiltTWGGFFVbYVcsPrpgVM4CVeucKK6w4kMUtKwJAYYUVdr4rKWJA"
	@"YW/G3HVw3Iu2XWFFwnjezwvsbFEErKQKoPDghd0Ij/EVyFfMrPD+bzOhvCpvfd5duzIfo9gELqywItEp7AY9J+6KffTi6BdJ07WZ"
	@"eRVW2A0bAIohcGGFFVbYDWpFC6iwokorLmZhN+jhKQJAYeecucJtXfTVu6EuXXFOrg8rWkCFFa6qsMIKK7Kh4rIXAaCwG++qXsSD"
	@"c908a4Ui2HX7ZBZg8OI6FFe1sNe3SzMDKHLPle76i9tXWHEkigBQ2FV4zgAKYNm/UAAjQEDC/wOI8AMyH9oIQNBIEIQL/wYHgLDw"
	@"Nxy47O/l2m/dH7zu0838f6/68yI5KKyw6yMGFy2gayIEiEGZeW9hSOCFYMjljQCMBNSA3MErkIcKGmyZrzfCshc0s1c7Q0X5Xlhh"
	@"hV07FcANnCRm39wImIRYADCCc+ZAQhyzCJB57lAiRBY8f+bPQwAQqAAqWQHRTdcJCRVG+DtviP3ia8cIFne2sMKuF8foroVveIP7"
	@"CGbOHXlnRwlElASpwpt5g5YADe4bcECoEXS5SxYCKjAi5P4SIoMzSBYeBJTw+8a3+Pl4TR/iwgq7Xg/bDREAUIAKuNzbknDe0nhd"
	@"efuP3rnqgU2dTqtxphHRFABDHyifEyCPHFwWTgyE0JxABJaFijAIMHvb/rywwooAcJ2Yu/5u/8o7AcsbLmIAaWI99s7/6aEdP7yn"
	@"vmd06ztunjh8avHEgggtz+LPSc0psODhqUBEF0NAIR2Cyw9Vg5kDBOcH2wuv2KtuBRerwivr0K64Z6E4Wlfeik3gayT3d0sAHxGD"
	@"H1g3OHTzyOnk6Jn2sWRMNr/7JiNohIFGZ6At6+aHWbGFhz4yIDWfWju1lkmYG2d/wWAeMDmnCriw/Fr+k/ypzCbSxVN6yf3dZSp/"
	@"C6h+YTdcALhoNYyr5tesGwUkc7aqhLTnW7aofVG97HqrKHcmGlCAgEJg7py/DcAcNAwIhFSo79PhB9b1bK97agCMYrnPp7yZPpCZ"
	@"EaRBwAxdSqpqkS2uFGe9smJAEbGuvLkr/OBdmed2ZelEspuhw4JHd2RnoTM9NTW0anUp6T37neMv/NbjaBoMRiWgyFP6bLqbOXgz"
	@"kGaR3vHn33PfX3x4413bTr9yrHW24RCZmiBsDEDPSfD5Wp9Kwn8lwfBPwuxauKoXNqPe/KcqKpjimlzha3vtPDIXWnTlDwrJyx3q"
	@"zewKvMsl8v7MAgAsxAKB0XwMnv3Gya8+/flSJe7MdthhJGWvKU0JeObrAMh2yEL0EDFVrWysbHho1+HS6bVb+zfctXn22QmKOIoi"
	@"8TAzVPt6kk7a6SSvk3ZZfikjgLBONmjmNXhRu/HgCtzxArNQ2PUU4N9aAHj75/61XuGSP1fnNayv2SfWwpA2Q/JniB0NWE06m/Wd"
	@"2Y4ICCTWhsFZ7OBhagzNLjM4mDN45IsClVpfUvHGNG13FucWAHikoZ+jEBAd7z09BAI4pVFSmDgxbwAc1MOCr18T469/ZNOG1UO/"
	@"9gcvfe9kQ4Sp2tWK6691it7S+77ND3kZvuNyWJblqx0A6MyMonCwNCv28qJPL+f1fB0Tkdfpsl770fHK54XXwtV4nc9wDW0CX44r"
	@"tQIyNWbrWQx5fEB5hlBgSkj4iUDDhpgK1BxJM5/3j2wpXwcAuDgmTYxOo7mzswCydpGFikHTVsfCnoDRSA3bA2mKEqBIUwhBibxP"
	@"btvQ91PvGu6vuGPzNz3+X59WUASqRf576e6+4fytOwvL4SZgaiZQgalBQcARnsUm9w3c6bq0MexaCQA3dk29bAsgNPGXuYI8GkCg"
	@"IBQJXGSI6AmmBgN9lhVaNtR3cQQ6QtKFtHVqAQjwoRAnPEwdYOpA8eZTR3gPYtVDG2754N2tqcUnfue7nYOLUIBu39nGH704u3Pr"
	@"6icPnDRA6BJVwBd38NLddjvnB5bFayHUcM/W9Wenpo/PLABANpLnVaTyWNF3+To4opc8hl3nXECv2gK6dsYD2cfrLnYthYGM78eo"
	@"gITtAA84gwN9qoo0YuzhDB4GI5wBRjMBvBGaphWJZo+MNyeaoORfN4sDCsaIU/WMYN6jn3f/9Ds2feKm2VKyxtbfIfa9X/2yeBA4"
	@"tKB/9f8+MFA7eWqigWx67LIhdGGXJv0P0X0pImi29S2R+Z9458avPqVHZhYYEV7zcu8txIBL25Z5/de5HI/VShnmXbEYdmljgFz3"
	@"1+u8luU1WAYyDwDGQPkm4b4YFGYwT3iDmsBIGKysvRv7EkloJhYGBKEpHDA+SNJOkrS00Tr9/CGdS+kiMwDZb4JQsGOJutRSLa/r"
	@"ec/f/djGH7/tlEwt+AWFb55tQkFLnWlEzrbt8ETDsnGzUnzxHF6i03nOHy1z/WIQ0qnZhh553ya9Z3V2g7ONDt5A3rCAJ11ukxvt"
	@"uFxT2YSZ5TtcFjZ1CZiZZLhL5B2gDO2pEqXE1g/u+cg//cnNn7zZUx0pIISZ48huqKmpqi6cnoMBpqQBkrEJGQFEYuatvKX67r//"
	@"sf77V59pTJWj+upkzSu/+cwL/+1RZ1QiZeTNgRQyhSSIVAHvr2T6fwlRdNecN8lCOnIQAMIkKNx6MX1g89BNteSBjb2rRagWUZxB"
	@"3hqR08VvxlytR3j5bVpZH/5aaGS91edFrrWn9IbLLJZ/EgMMwpzdOUvoCUhYEqCJRbb5/u2Ndbr75+4dfNfqxLyRgIM40ALNv4NE"
	@"sXNx3GomBJwpA8402zeTyImq9Wzoe+/f/KHKnsHx1vhQuVY7EX/3n3zp2f/zu77hjWYmNDWomSmyYuQSMMNdVA13BZ6cq9IBCtys"
	@"BoICiuXx3oxl4KGb+yrJ/J5Rd+eoA5xnFM4Eb1TvVlhRAbzd03NNIdVI4tyS3syCG7eg7yKBt0FCE8CgSPHy157mXNPX9Z7PvFNG"
	@"nS6xgma5uaZWikuRxp12CiDKRgohBDgRpj7V1bz/b3wouqU215la3zM0/73TX/t7nx//0mExoVCzVpQSCun+XcuI5gq7ZD0gy25d"
	@"aP8pxDSmCtN1ve6BrRW0pscqi+/Z1RfDKFDSaNf3AKaIAVcyYZKr8q5F4n/OxQOXc3kKAyQUH/qzH9q8czOgETPyHjNPyvEvHTn8"
	@"W8/W0nJ9z/CmD9xkZqSJpgIFUoCddoegm2fj9AIBb2ZOKIFGTr0Z6rjrr7yrfGf/dDI3jOr+//vpb//Klxb2zTlH8wolIEZTCpgV"
	@"H2CUMw9p8ZhdIvdv1o0Bgb6VKJGiULUHNpU39KsmSeSb79szuFFU047QlsnCFVbY27UbSxLyWkMU5AGpq+wCCUJgoiboaDI3Ndea"
	@"bwozn2s0kIScffF0dWNtcM/q3lrv8e8c8Is+CipgAGBala0f3t04MH348y/Qi8FMJPSCACp190/ds+lDexbSueG077l/+72X/sOz"
	@"1iJiIjUBVMLSQFgVyHRlDCSMAYx+NVsm5/1kRR/Hpa8lpDMDLALW9MYfuWnsL7xzZPOA0tPBD1Yr/b0DzSSdmGm3zGgQiggBSODq"
	@"6L5QYYUVAeCatKyTk3NrLiN0trzVH9oAkpVTs6dnWwstOIYloBwbZOZA5cTLZ1bfun5s16rJwyfnXp4FYxUjKQYt6a4P33b2xVNn"
	@"vn0URBQ6N0JzVG+jP7Bxx8/fNRO3Bhs9z/yLbx7+/X10Qhh9rhxgAhopghLgjGYZ9ej5eNXLcpEAQIKgca5dEOYhDoGVLkDhIUSU"
	@"oWhXqOtjpgYqgJgNE/eOVX/m3v6//sH1P3Vf77Z6x5IkpsC8s/buLZWHbxt6x7rqcIK0hflOmpgBIjkFFOhAd5lvT2FFACjsolJX"
	@"ApL10EMkkEyeEQyPsXU9GxiFfjsluAZmLfzAyykwg4ifS86cOLn9gZ09g9VDX9tnKmDG3Gmm2967Z/LZkxPPnXaMadBQYSjL63pu"
	@"+8UHdFh6puTJ3/j6qa8cdU4CwlSW69KLCehMGLy/dVvVclkvk2SDZuZcR5kEpgASQDP5igTO+UArLwKQmfMnsaqn9PG7t/6PD2/9"
	@"yx9Y/6Ed0YZ4sieZFt9x4oDEqApvnbk+Xdg5Wnrvras/cPemWzaPtRJ3fHIxka4GaLgwRQe9sCIAXMZ2zcWltS6o9RoARoAwW/eR"
	@"pRbLkoivSU764gAXKNgyxxe4IehAEWkfbzbRvvW99x575kDz1IIALhAGqG25fdvUsyenjk46Vw6ZfQR6Zzt/5u7R+1cnx5pP//o3"
	@"Jx85HTuBOQ3eNUtKgYwIyDT2aho+GmFRGENcNk/bZbZj1hlfUrMMDbCl4WcGkLUcKOuu7n7sxZ6LTJ5H6NPmYmN+vtNoxDH6h0Zd"
	@"HFHblrQJJQHzpSiScv9cNHJ01j9zYPLxA5PPHZ8ab5kCQs2/OguWiOvAz1zJUWURAK5AAMhyVWQbngZ6UnManyXPFcSBTaCAMWyG"
	@"iYfTpT5RF4pjBJxEky+eqQ73Dm4YOPHYsZKLAQReiKTVmTo00V5sQWjwApqh946Be3/hPfMnph7/9a/PPzXtXARvIcOnaPD5zL/p"
	@"6D1j9/zYPdNT0+3xDukAjQKVNC8fEDFTuFniOO0WAkKIGGnmuuVBFiuIfDptK+s4SabOpi3lqUb69JnWV/bNfevF+edOthasPFrr"
	@"rVrTfFgNiKes/+tHo3/9zYlf//Kp33xq8tsnG2ebpjBCBVDQJAJIKG+MLe1iR6wIAFc0qL6dVyByJk7J8tYIXT+a7XYGKLhJ+KwR"
	@"CGdGmGb0oFkbKcyxKdRA/u/l9P5jux+85ezBk525lFFJNYVw7th0u9GCZJxxBhrtzp+5N+qLvvuPvtTau0iJ1ExhQoWoqcEMEWhw"
	@"RhXb/SO3bXlgx9H9xxYPzpMWwhIz2frL9PgJKEF2YNkPI9LBDMHdMQ5kFhJmA+yOhVcYNolACUZawH+K0AkVPNvW759u/vHz09qW"
	@"B3eNIlmA6Xzfpr/xu6d++UsnHz25eLqdegmVoBLmspvrIISZC7x+RQAovFkRAK6pp126DRYBNCPTsdADCvGBol1dANMAh1aATkRI"
	@"ZImuhPmBMQz+RKK00aFprG56fBbi6I2mDNHEIEZDBPNr3rFm9323fuWf/1Frf0OkBPXIqhCYw9DmkZsf2EOH+fF5R1GLZo5NHvre"
	@"wclnzjKNLFtGdgYGRZrLJGCVt/Iz6XqaRBSzhDUMbRlqd1rWTqMwl+4GjHxResWZgj4remiAqmk4Iy7qwCam2++7bWig0oli9/Rk"
	@"+Ve/fHJKSeeMqqSpAyNQjMaMGDwsjygKnqYi8t3gAeBayw7YzXDhYNqzo/eev/DuvptHJo6cZsvCgBdmpY09m96/o3bzCFaVUSNj"
	@"r6miE5YsTIQUIQMhuwKIQqs+ksmjk4tzTaXCW2SOoCLf/oUTRIZ0za61L3zn+YW9c85FijQQTIACIC5FazetbTZbpw+e9m0FI6Ml"
	@"863WeIOpy/jniTyK2WVyMNnVyf4Igo7i4d2q+J1/9aHbf+a+wa3DZ54/bo2U4rpamMwP8Qr0et25S/eS0uAMIpB2kt62quf2tT0S"
	@"V/7Lk/Nf2D8XC1IzMKwOBw04ywj6clrpYgZQ2Fuyq8kGepmWcq+kPtRbSvcI5yCeyTt+/P7aw+tGfKkz1zr4W8+XJErMu3r03r/0"
	@"g4P3r15I5ySJtOHb07PNMwuTByZnDkyOv3Lan+rAe0BFREhvamYgoSIs+bbCIFADPCLAB89iVGgqxP6v7gMg4uBTcfn0AQSobd3/"
	@"xL7sXxCpUZjABXUC7yzy2XTRZ/LAWIoBl/Y6L71qmEpTTP3692wfe2jr/vaxre/bsvobB4985YAEvOOSlM4KdXuafelzCKGVpiJs"
	@"G769r/nDt9eaSfzNl094iMtqJNKUMA1EsJBwKQIdeLeEKlxbYW/m2bwO6aCvWT3ILCM3+EYaaVlVmBqCArBqT71vcNPINGdbbi5m"
	@"rCXH4Up5Z+/GB9dsXkB6qjn30uTh7+0/+/QJnfEEnDgACh9iqJgPe6Vd7Rcy0L4Z4GmMQaUZ1OjglYQ4531KUA1C50gYUgBUUVEL"
	@"o2YJsFCYZ2AEsnOmjJfwOuuS+1LAjFli3J5PtKEDlf5kOp2fmA+JsmjW7DaBZQCrFen1lusad7tfMHjwO4enji2MnW3b0yfaZJSq"
	@"ATSFBwmfrz84wAuMCEwgoRxKC/dX2Jt5Nq9mC+iGGeOE5X0DzZiCOHPoDFvRie8ePvzFvehoSqVIZ7HV0sbg2IC04BaFLXGdKE7E"
	@"mbhq5FZVhm9dtfVd21ffuT5lOntq2toGODgzmFMh1BNBTcbMu4yfI1ufVThAKaYaprzOGZ15gEqDwOjMxExBD1EFjZIt/8IAag4A"
	@"zSirkW2g8jwn9javE5dW47J8ltHCycn2/EK9Ee/9nSfPPHGCiATGEACyJYoVei7QBbSG/5NA6xE4gYi5xO7bvuaZU4v/fd+0c6ZU"
	@"C6jQLk8sBPDL9OACg6xew08CVxxx5MV9x5WXf1wH1x3XOJNUd2Nfl34S9l2zMZ7A1Z1UHAgK495yX73aM1Qtj1ajkUo8Eg2sq49t"
	@"GGunmHz67JE/fPHE949ZO0j9Zm16M4zG/NCO0Y1DODlnX3l58kRbBS5FDHYMSsAZUsYOKWGa+VxnQWoAiowILsNZmrewikBoaFXn"
	@"HedYAEGSdZzoAQtLrenbvETn30BBwLkHtKMQxgBXRXft1a4Xx2HQDP4qJNT0x9+15+zU4lf3HhYRUzFRZwrrSrJdcL0u/wVZAQ9a"
	@"YTdgAFhxsSp/UjMZLwAMBMyvZWWgH31j/XDs7x9cNzz20ndemDu7QBGzQBmd7qrxH/7Yroe29EjSafnoiZP69z730pPTHVDCipiY"
	@"icG7wAv3BhR+UVApcQz+X6kARKEELSYU8AYAkQVYE4UGuwx6YQEaSqHqDUJFR4EAfl2t0vEYb7Q0Y8JQMc9X1eS8MZ6aIvBc5wHg"
	@"hlSAY5cSMrsEEq4BhTClCEWNygQB55fzP7sscISyM1L/jz689X/6gb7GxFFHpx0t1Uf+47Otv/T7xxLS05beKwhN9qOybmBo/XBU"
	@"c1HVleI4crFP0Gm02jOtxsTC7PiUn0iwmH86RrkIfUqjMdvUDQQNAgnRYQUPZa+hAxFWxNMYAJBmMCwBLcNJ3XjOvQgAl+OaXHND"
	@"4BvyBtv5//RL9QGgXqGAUEiBOELEzCBeNXAIgTDzA87dsblu86ediyNAhdKeuGVt31gPTjVDZ1kJQ+Q23r5158N7erfU+zYOaZ0N"
	@"aXim3rfNqxPnU8BHspik000/mc7smzj18vHJgxOtY4tISClRUwurC2GEgBAL1LpcPYW93QMRVv8kDYJx2dKIwrpb0tfVZS7c+tW6"
	@"blFxEa/Bu9pFhufcaGIZKU9iSpBmpHlnTrM+OElLYA1N6Ly02g4RzZlUGlJqh76yZXhBA6LeeGJhHEfGK2dOxH3lqF5xtbKrOlYi"
	@"jQxAWxKW226Nw6bKyN1Da9Kd7Yn5madO7/2tZ+ZfmY/AlM4szSYEMEB9iAMosv9LVZkr4TRw/8EHrVDCLN8fL5xdYW/fbqwAsHL6"
	@"SznFgYgZo7D7GRy9wat6gA6RKg0pQWOJbtGn33p2/KOfWOc6x9phXai+7uuPnJ5ow5yqEuZUUqg/8I0X8Q0gzpavpCxxvdw3XOtf"
	@"P9i3od67rr861lNd08fB3jlBM/URGn64NfJDW28bqn/37/+xNgD1Pav7+kaq4/vPsE0jYRa0Df0ldU7decmN9fxnHUGzTB8YBDwv"
	@"3xJeYTeo3XCCMCsk/+sKRTk6EF7zka069KypDm0ZazWa2lGTyExKpjTzjvtONCC9a9eus3J1Rob//Xcn/8U3js0FsqGcUA0wETon"
	@"Akd16NBa9LNJ89Ti9MuTZx4/efzbB49969CpJ44tHJypJJWeWr2vr8IolSh2Uzz0pb3asagW3ffXP7zn59/hrTnx9FnJNA0v/VDp"
	@"Rub8IrKliwyN25UCY/FkFXapK4CLmCesrLHMW03/r+K3W+I5MG8KHxlq6N1RX3XT2uG1Y33WP71vcvKVs0AcWOZSkDAFJgy/9CcH"
	@"f/uxYxtH+07NNJ49014EhGLmDHD0pKQWKxOomCKXIDDQBe1HqrBtaTuZmZiaeXrqwOdfdBuq63avXX3LaL3a/+znn9Z5RUSk0FbL"
	@"qVkSxtDhIKktURMX6f8lOQaB/PVcih+75p6sogewYpOMwq6l05lPdNVyWFBUK+34wJ7KTX3b79s2PTGx/5v7Tn7naOdYC4k4iEFV"
	@"CHgHmlGcU/PaBQo6gZqDwETFiynplCVBG0ojvQV0vzE8GjkJc8Y8DYoZzYK0PAgkoDjS1Ktb5XrXVOdfmota4hmZAUgFlwynmfGe"
	@"3rDYD547UGe+5nftjdkLfE4RAAp72/dh2YKYCM1gYbWqFm340O60hvTY9MQzp5KzKQFHguaDigwjakcBuhhKoiNALIAhUSgAKQFq"
	@"TLMFUykRSaKKDGdqLqjOAF413/TVoMGV6QALg2qYIw2pqCoZuEtJB5OwmSTQSwVR7/qUGzVlY1d8Ic8EMs2DXBDibT3xXI476+6O"
	@"Mdci6tKr2oV/yYrMurC3ntgWLcLXvSYkUMWmD2y55Wfv7L99BAQldP8BAaLs8RcyLjnnohKcEI6IRAC4HhlcPwxHMl4m1yLCID9G"
	@"xCLiIjoBRUiyb1193S3rAUgE50oSuUhYgggEjEkHEhLIqjMxXlICn3UQjaGQwmW+qUgoVkK6JgDhgAiIc6lSEJKJMTiiK7IZtHey"
	@"lQSHiJBroQtUOJNLaO66uWErjIJj6aM60hl090/ffc//8GDtntUb771pfO+x5ulFigsE71QhGFNMBOacmQZON9Cb9myqvufPf2T+"
	@"5PTcqRmSQSIKcITAgT1OnVJNIFAYFY5mVqlVPvSXP9yIm5MvTUaOnl4JaAAaWhQQh5n+rgY5gox9U7pJaU7HwOKZXHmhRHMWp0AY"
	@"5WCaaRNZHtWdQEK1YUQu2GxFALie7EoQaZlZUR5eeE1IiggFZp4DsuEHdh2XicPJCa6NN71zKwDRDFhpBEy9eTVV9ciUQ5xCR9+3"
	@"+WP/5Odm5yaOPXuYIpmmY+AXE5jXNXs23ffz7zMHVYOjGUyN5NyJ2T/8t1+wBQgcU2HqArMoAJopAjVR0CyE5bzD4aNnysXFbV2J"
	@"nt9Ik9A7VC6pb+oyl2ACy2SKcjpBiNFfKqmxt5mrFaduhQWASxLhr7M+Ule0gIBzztramm0PlPvrcTVOOH9qNj/rOQwm6wcrCJUI"
	@"oFpnw5/d8+Df+KHTZ08+8R+/HTkXJoQatoYAowKYHD+75d17bvnk7Saq9BDJtsFEZl6cOfD1fQ4idDQRhdB5OCOVkdJZTjeM8xXZ"
	@"C7sWT9SFD8iF7JsRJApPvaGrpgBmDKJipAksAsVDPfySaMEK1V1bmZ7humoBXaqjfN30i8Jbi4iIAI4UTf3M2Ym1o6sGrHbgy3v3"
	@"/e6zSC0TCwwEAEH7kHCkUZTp9k/fuvNn7223Fh//53+aHGs7ODVPBL1hQpQwgSTzbbc+3v7w7cdfOdA50RJXglro5NMxU5WiqaQO"
	@"iMxqYt6gcBAi4/uhkcjm0lKU4CvIcbzKc5ShvpYxOYV7CqPQGYSRQWAaRKyRzQiCQM+lcVvFASoCwMq4Om/+ubq4CGRmpmqWmkP7"
	@"2OLBb7105OsvH//aQWsDIE3D4ykQs0w0nqBauuMzd+z66Tujsh74vWdO/dERcSUzGA2kZINcH94Gaj62sYd2DGwYOfbEK9KwsDPg"
	@"jKZiFgoFi4Aq8LPvWfu3P75x12Dt5SOTC6oUB0SOANRIMCJIavFArlyznLY7w/TQAeKoYc9AJfQXfUS4fOtYwLwPWfjnlZRoXocB"
	@"4JpNrC7ulfNuptCTAutYMp8SpCM0EorRBELrNoxoqqs/snnbz93b7k07z04/868esVaQzvKE0Vzw+hmolADQ6jRWPbBlYPeaZKE5"
	@"/fRp5yTTkqQnzRkAMeMHdtb+4c/subn37LtvHlpolb93cMYkVovNEgmVgkWEkVp0gVbweV72DwMAJzQzjYfiW374zts+eWf/zoHZ"
	@"6ZnOTOIAhSDgyMDzWEiLLP76sIIM7o0yplebOF2SMVRObR9kF0UtAPydmXlTUtQUYtRcIdfU1PrvH7vpFx5YdM3yuHv6vzyWTnq6"
	@"sH1lDjCqiqh5MUeoGkjqRLpwaKq+a3T7R28/9b1D7ZcW6ESNgdffCNDUrK/satJE43Qcy/o1tQhIVHPFAusiQIx4PdGCwq5tEwAG"
	@"nzlzIWGmMuge+n9/cMt7d85xdl1p6/b37P6TX/r8wiuzoANotPOEQAvv/yazxmt/Xi3F3boGzouCKQSAowlMqAA8qCRUsmatqVW2"
	@"9N71/3rP4lDay57xLx6Yf2KckTjVAPpRwpuaT42UnPyTQiSY2XumrMRa2fqxPXBB7xECgVEl7ADJN/bN/LfvTU/13/p0Y83nHzu+"
	@"CJgoLHHIN4ShBr3RIRjsTlaFlBXnCkNIlwDtpARc2IZ3blr94KbjyaG5zulTC8erOwZ2fXC3EQIDPJhapvxT2CXoHxQVwFW4Dddu"
	@"KA4rr9lTaQnSgLkDzAfXLFSlM2iVd/y59+iWOPZtOdZ+5Q+eo9JENYPsRWqdkW29w8M9Lz8zqR3L+zYAMPnsieb4QnO0s/q+Lcdu"
	@"fnnxhdlKXE6STnDnpkbIyZb+rd/c/x++2j/X7OyfbhppZkKfrwMQQRByJXgCnrfj+uoc+m+qq818SZaACU27lyD7u12Vynxf9pqm"
	@"7AybxNkmcK6sObp+VVvabV3oE3GptFvzw2tGEIFJKiFmZEsDvMx3jejy31GyIdkKFMBZQUBV9+Z9aFH3Xe5Ts0zdO1MDCLrhYkzN"
	@"b/nUbZt+aM+MnxxN68/960fnnp2gI3yQ5DIzkyo//ov3Pfzp28cnG6f3zQgFFFjkaK35Zv3mVZVNI1KWkuHs94+LOq9qzmBhwKcC"
	@"tIET8+2JVpppO56/+XPtHmuCzLx85qwzrfUMv5I58KUOON+sNwt7shFIQmnRcHnk9jWDd47Wto+Wx2qJdfxiAjU65nuzDiJLZAvX"
	@"XmjsXggBhE6h5ZHKnnfePMvFtiTi3aiMHnz0wMknjxOCfBsQy5pAl9wVBBIsQUQYCImcqZqZ8Nq9kteHRW/aO1kRAK6KXwPozVdv"
	@"qt38ydtnOFWP66e+duLU1w8JY3gNi1oIPfpYkp7B/RPJfFtJht49Apq0jZNPHLjrnVvmpL3+/p0HvrC3uW9uaQWIXekZkDSIma40"
	@"yMcSUD38KZNUgRAQ+LBIYXAAAd9l0yHEXme/iVAhNTbzaZT23bN23bt22ig7Li1FpX51w7NbF18+O/HtA63jTbrA5OdpzuhguNa0"
	@"e8lALK3B/WfVDHH40QMHvvHKtodumsZsT6Uy+czE3v/+HBXSTWVDoXjZMtwQqFXSQIVu5ge3DkEwfXgKaeEGroEKoLCr9cwKxMRu"
	@"+rk76ncOt327Ml1+8je+kY53IJavaOYTp0QPv3Tima/tnXx+iuZM1WgUF1J5r8mOd+1q17TcW8VUa+LpU04EakKR8x/olac7ck5q"
	@"HwjtRAQUEqRSAwCekKBk6UDJZ9pvXAKAamntzqH1H79ltpbMcT5BO7FWSxbTXlRX1wZ3rWklSefYggNdYLGDA92lWp29ZN4/uFrK"
	@"suaYUWjeDj19cOrYlJ1JDnz1pUf/03ebJ5sEFGKyVDdw2QDkrb+/LL3MOf8DGBSmRcIKS0l3f/qW+37xPZs/tJO9Mr73dBEDigBw"
	@"o94eAmbRqp47/vx7FqvN0Z6Rl/7r989+5WhJnIJGGI1BLRYgmMx0MKNiTuGzfF5NGAHet9KxO9ZXNtZS+FKlfPyxV2zexxRYV36S"
	@"y1zpCrMlpRQTggHaaDCDGjRnOgOohLksyC3ribz+K5vKULThY7sWR7RtrRiuRBeJM8KrNqTd6dFVN22mYOHIFIy0EF6ureb1UgAI"
	@"vpjdmgBC0aZOvzx57NEj48+P24IXUBnBLc/7uTxYXkQMCIGDPG/0EqpciAkpasnQ7aN3/aUHJ+rzi+X2lp1bT+0/3jrWuHzth+uy"
	@"uX3hl3qt7yiX6ZwVdmkupsGRfjGZe2lyMzfMf/vs4T94scQIaqICM5rSVAxh5CviSKHlu/5mpKmpONFFPfXskaqWms2F8paB+u5R"
	@"AwgnXW/YbYuv3K6rBQ5rVTPU2Lujv2dbjSORRmrmjWZChSlUoZZfp9epdgjEEAN6N9ZlTU+HaUkiIVOIasS0RHUAzScLnBl8+KaR"
	@"D233sZmjQkm9pqYmocwz5umCCRFIgWgKZy5mHJElcWQExDTQq2j4pXNKpYuigbJM3MZ898/Z/4IcBcyYAhjbtj6J0WguJkmzGSfD"
	@"29cXfuDtRv3X9slFBXBNmwYMRkdPPn148vFTL/z+0+m0NyIVNaiYkaHPYQIxONBUVGGiS87NMgpPa7G16f7tzbJHhPJCdOaxI1AC"
	@"VAnA0ZVbACy1gIRUoLypuvFTdwy+a1vttjX1W1dX19XU+bTRQssAmCMzChx5IywQyVjhq9vrtd1jHSRmVKcaKcOuLCnGEp3Bt6Uz"
	@"dNNGW2wvHp5hkPW89tyB0cBsFzgjhshigwHmQW9iYmY+gsbn4KneGEr3WgwuIR81Q6kU9fT0pGl6/itZJkwBhUW2+Z6tvYOVaqli"
	@"J/zezz3VPtO8jlcPr24J4q78ty3c+ls6BEObBuLBuDXenjsxra00DDdzMAcgkZEmahY5AJYSDGMBLjG9hPJdksXW2O0b3cYafdJf"
	@"HTz6+Cs6m0AEVDMDRGDRG+TE12rqnzc2AFqMTQ/v6tkzNs4ZHyfskdKaav2m4dqWEZbYnmuiqUKSAs1WLF6vBhPCtHdDtX/3WEM7"
	@"BEVSQUpjpHDwSklE6MSJ99YZ2LRu4fR0eqYp4q41OCDzIo+WzQGM2Rw4BKx8iJ61fTzgmbEA8U1wwV2gcpHFDAmTF0OtVr15986p"
	@"yekkSZf9JgkxUQgobJxaGH/pVHm2Z/b700/9+0cWXpomWbBQXCanei0GgBsQcvrqhBMgYvzY3/jhoc2DrzxyIHIRLZDykyZmgBAa"
	@"WjdKodFDgo4gBWIwpQT4IgAhrW3Rqr5Vd222tFXv7Z99eWLu4GRg+s9+BeauNeTKmy8BJHNfpdHy6Hu2TvU0O1FboKn5NlrtKLWB"
	@"eGjX2oEtY6n59tQ8EotkuQ7ba7ywMyiiwVLfrWMNSZl7Iw9RoUCVMDoRiqAlHY1ldHhsdt8pbfhrUb0dmewoECBiWML38/yJyDJQ"
	@"7UUe48B5rpqBzJIknZqaarc754dGCZRUAjMKmmcbJ588cvqpY53pdgniVxwk4Qp6sLf5RkUL6BqNAVmy5nBmfPzwc0db0y0LYh0m"
	@"QBy8NM0gBrNICVWGB1rEoASVBpImDtrdhVKmWx/a3Sl1eko9Z79/Ymbv2ZiiGQg0V/+QFRl9CTqIwSob+vruWj9fakXwZQ91DnBC"
	@"SZm22I4GS2M3re5b3T83NZPOpczwmq9pAoihU7KePWukImbekUoJObRBxCjIOJKESNOkUuuLovL8vrM0XmsuIOi7GdSWPLvLVN7y"
	@"WJDNgEiAAsfu1sCbaTGd69lFxMyiKCqXY+/VDJ1Omv/OEhaIJiBoElZXgmodnBCiV3aWzouHOa1IKwLA20o6uy5iWbZEvqWs6TUe"
	@"5uwYKudPzrcm2yFTzbHuNPruB3BAH/CDm2s//+5NveYPTbZCxz/gF2no4h0Jthea1f6+dWPrjj524KXPPyELDNpQFrrhVOtKhOAN"
	@"3GJY2Dz3u0q2XUSSIqH+IC5wH8Q5F+gt+S8sa9t3PYiQcEYBFFbaPtC3e7QtrdgjUqcQg4ghIoWWIGm4pGdNfWz7utR3GqfnoBS6"
	@"TII9F0HM/yxhgOK9798+JiNl9V5IQ5hbwiiBTFlpAF1igHUs7V811JieTk42KbKk6vCqx+fKJoDMHnnFuYKky2/rsk8YlgmXrVW/"
	@"4Zk4z7WDZiiXS729vc1mE6CTwD/BvGMXPL0zeoMEhg21GE7N6/JiGBdKjy59uNc/MsQ5pcxyQKrdUD3qC2NbEQDe6qPGc/xXCSSp"
	@"EaghXZLAo58X0G//wRYRnkPFuNSizfa2DHev7fv//dS2j2xs3nbz5if2T5+cT0AJ0z0ENHeYAtAstTPfP3ryWwcP/smLmIaJGL0Y"
	@"DC4oQL2JnkieRmbAesuhhRS6TGYeCizxx4WIgKVfJLv08lzmf/imAsAFkSM44oBvgQHR1v7+HUOptY3OIzKBBe4bGkgVekErTVxv"
	@"afWO1WlPp3F0jolEImoGCVsCAGAiMAGhDuigOtZX2tGXeDWaimZf1nRJgy30L8IqU9mqo32zz59imxI+IJd/B17Ccftb5OK3C1Be"
	@"F6ygL/tPhnwn0N74pfOkAAzCQ/l/SHzSbLYiIHLiYBFowqyyYBgueCHACISpj+GplsdkCTMCGBwcIeFGw3DLfTtqQ7XpM7Ny4SrL"
	@"0mmRCzgslmcRdsmbKivLCjK4N23nHjHSGXDTe/fEqyuGJDzSigxleI6PfnvvFiQDXuuRE6EBY4M9tV5pzU/XKm54oMdyfHf2UFOD"
	@"/w8/0FSnj01aRwGlpUqowOABIxwsIuI3OBhECiqWkENBP5KiZolVfN+22vADq0bft3bg7jG3tgIzeIuDTDHR3cfNuxB5ZLA39C8S"
	@"OEw1cN2JIQM1hniTKRXQ8rdB13VZ+LlTxh6xMhLX1PakLg7ff9OqH9qtdSTqKRlySsNnUoBpRpVhmDk1Lh0D6MM6bRZ/GXj6lp8O"
	@"EaaW9q0dGrljvZlC3NLu1VJz/TIdzDf+5cs0mhYlfXbIFOYBnw3YNUCU4eigZSKCiVcCHpEZBCnMzGLAVzT91I7BX//kth+5ebhi"
	@"IGLCZfWKwMMpIlpMpTjWB+udpPM6V8AAg4JB8xiRIQIcVJAS6WtlOjeU1umlrACu/8jJZd/UIHW562ffNz010zg8nfkOWreHym6T"
	@"5M20VN5G49vI6ZlGvVrtGV3/31+c/+z3jreMyjwnWkYA363/KEQJlYFKkqRh5puXxCFMGF6XHQFZmwS2XCaQ9LTyzt61n9g1/ND2"
	@"vj2rqztGqrvH+m9fXxrraU7Mpgsp6NCllgmLRTyvp/SG2T8JhhW4rjrx0osYDSht7OvfMdq0tgm5RGNmkvUMSKOawbHjdFHbvatr"
	@"fSPVhWPT2vBCMcJMGD4rIYCDU6jGfmDXWFqSlD4UCszof/LtiQCkyVMBA3pr1el9p9HUpe98zrz1OvEy3a65wS0d+ewShiLRgTSD"
	@"0MHQ69xQb3m2nfowPckakGZq7xgr/cZP7X54W8+eHWPf2jt1stFxEmCrGbtHEDUORdepk2dnpuboXxefyoBskHCwNRwcFpIWl6cF"
	@"dN3PT0JbVFxJNa3d1L/9J98xPzk99cRJobNcwzH83lKX/LI96sH5CGUh1cdfmvra8yf/5OmzU6mJ0OuyPvnyRm9oSTvu/Mxdt/3s"
	@"A4mkcy9PZh8eBETfXNkS8OQZotwgEim079bBHT95f7opnmO7gbSJpMWmVn1t2/DY9g2NydnOeEOyHsS5XbI8Yr7RZbLulGVpo3VZ"
	@"95mkAaVV1fqO4Za0INlgQ0L/C1RSuxHEVGmgJtYuD1cH1g4uHp/2CynpgIwEM+hwChwBr75v22A82teWxDkXO+dygeUgsBMQL2ag"
	@"c6aWaBrVyjqXtA7PcklZWS4YgVwnzVHrJhDhK2o3EXIEad7RaBiO7Jd+9I6/+KHdh05MHZpuitBgGmZGqp+5Y/gT25FMn1WJv/Dc"
	@"zJH5dkQHi8KmQqZHFE4dnXb0DalCmXODIEAhSKAEK4ClRQvoYrJ/Zp0KAkD9zvWtfu3bOeDqztSTS8g62mv0Fy9tUypQ3agnZYZ8"
	@"ftamjUaoV8vGbOfVtUH9BVFv6aZ37+q7dXjng7e6WExJYd47eRM0mXbOP0hAvVtXWffxu2aq7cXmoqkaFWIlMVprOpluruO2n7y7"
	@"d09dTUVCNhd6Okvq5Poab7w0GA/9GarCh4l4VhRo93EmALQT+HNzQjMalEgECeEFhIlqbFYCIhc1pSU7erf+2VvjNaXsVoKWN499"
	@"+LBNpOPNkotLUVyOyyUXl8RFURxHcSmOnRMAqkqhmYoTE2u51tCd62UohvkLMiO7CCd7LSdqpAjokNWQYpBs7uIFaaAcSdVq5ei2"
	@"Df23ri5vXV1bVsdRPfuA3WN9cavFqHLwdHJiYoEQNfP0YYU5BiNjZGFQrFkkf+PD6kEf0A2hfuD1En/f/n10l/ZzvEkCipVYNAhh"
	@"EAcTJ+ZoPXrTp+9pr5H+nurEM0fbp1sSyMy55HfzjOMcHt1L/CRbzu5IR+fCrj2xbGyXtxyy8w8D6NtpozldSuWlLz47/8qMIDbR"
	@"8B8zPMub6IQxz8mNVNrYh3bb7oFWZy6mpCLmEJuJAs4hcokmVsHw+rHZ/RM6n1CAjEBZLeuRZZtJ55xO55auW/ajnPiZcMjYHLh0"
	@"qQEgrrmBPasbpSSMZikqYVAs2aAyNGgcIQCEBhFKgiQe7htZPTpzZFwXUjonFDOa5CMVtZ6xau/O0UbaTlqdTqPVabYazWbqVZy4"
	@"yHUbbUsllCaVvnpyerF9YkGy4iuwVr9ZfGgXlfhWu9Kv9UhepnCyVB5nMjKgOIOAmsERKJHA4Obaft+RySf3nfnjp083vIVykGJQ"
	@"W+3kp+9ft6Wy6CX6/H78wb4pE3ioiYZxU1ClETgPU5iGLbbX7xsKIS5b+jYIzAVRnAL+cqkCwHm7fxdxzlZEALC86QDSe1/bNbj+"
	@"k7csuEZfpdKZaEx//2wWIpbDC/JBJ3lZvqZk1MYEo9zhC+gAc+fQt3dbUQRA5wDOvTJ79BsHFw7OEiWIAGn41O7NjCy4NFkgaWqV"
	@"tb1rP3jzYqnhLDUJdYYIQ6pPgo7STtvlvlq5Wp3be1p8NkfNH98Qns4JAMu9nplRBC42VaiBlLBaalBAJcdkggBcb1TbvarV48Po"
	@"VUIAYICbUDQfQQMqVFIgVKHjou/0jvYNjAzMHjhrTU8ExWTLW8nGXodNPYtpQzveVGFhwUAoJOmyOVC2ZCUIDamoivLsC6eQmgCa"
	@"I1iusxZQzicYemHOGdRUAzJLaIyMETQV0xTu8Fzr+VOLDW+KIHetYTdhezX+8XvHxmyyicpvfO/s85MdIc0ywgpWOLx1NIUmYZPg"
	@"TTUvRBCbGgwSJBsACJW0q7fzfk2lvJegBWS54WIH6Ctj5m4ZbVXw7kO3rZG6UHUR7ZE71qNOy3h2Q5eo6yMN0OUX5xJ+WeuSQljq"
	@"LHWW0tKlFYDzGs3ZU0pTb1AKaY4SWeRhCU1EHU08ohTO3mAM0uUNdYFbs7xzEDXQdyLAeU+YBCpOQduZAZYqXHlcGwN3rB16x2o1"
	@"E1pX8ib7KvYq5ypQ0JA0qLlOPFiKB0qITVXVACKSKEJMlW5Vom3v05QUQyaW1m3HiWmUY7SU4kGFqKo5qklsbqozLzcPrPvwTquY"
	@"UvOSKVuZ7TQ6puYoESMXxVKK43IlLpVEnKp5783MvEKN4ZNLqZ22qpv64w3VpcH6FTntV9LLdOEGIcaquB6xn7939d9+aNuO3oje"
	@"Yhg1UUYpncGXhBJJKk5dD8E4nwiNVW1APFA5NGvPH1k0OG/OgREESlcpPfCBd2++ZSvMKISB5sSi17kCDqKWoMf3rOnRknozOqcG"
	@"QpzlVNfXTCfnqkSFQhT+LdylABCkKfukdtv6lElEadPXNw0NbhmdfvasucA93xUgDG7pcu0yZn2PnNY+a/uY5f3rc7rN2QCAYdfL"
	@"sg0nM/E+MqSIkW2E6Ruw4wQCx9xvh0BXGenzpcRS35ESNAYsoCWNdEqFiHPi05LpfLww9v6bZ/dP29nU0XzG1R8ARee/L0kzFRFT"
	@"i1eXVj+0tb5quG26MDOfnFmcOzCRHJ33zdQhcoRn1rvyXjVViqNpLgxDA0WVlgOIMrV7oVEEqXmBRBQlxjvzo7ePjpxdM/HVU1Rh"
	@"pklIAOaNFrY9InM0lxeHeXxfVrUY6JQl8QvtPqvdtHrylQMWyojr8uEwSLZGHptvf/yONf/kR3fU/PyfuWnP3/rtF5+eSiJCAQ8R"
	@"EYO2PECBebPATerUbE1d6tLy5b7vvbR4pm3ZE0cDjUa/0Hn2W0/OTs2Frhxo4XE8rzO5XLlezfds7L3zFx4ob+mbOzD73L9/NDnW"
	@"gjjT9CryC12YAp57clZaBbDiU/sLElyByBKypDsDCHW7KNCzoW9kx6pFtMyZqsYD1eHb1kAgFE8SKlAgcDZQuguy4YLnLexL8VmX"
	@"2iY57DqrULQLij/3u2XezGDeYD5ozgMwZOz5gL6VFFUNaoLqUI9RAaekiaMwLPU7wkECykiIimOqTV1XWfUD25ShAeyW+kkXlPUB"
	@"XWMAYmx4/+7KPaumRzuLaxR7atWHNm7+9D0bfuyO3tsHfTVNzQMkHITmvXklAVHCi4WXMIUZoaQxBGmKgQpVo0FVW1AYHPwsFgbv"
	@"21y9ddBUxWWLzSDVawSJHM15g9E5MpubE2RoeTFbIKZ5WEpDwqS2ZQC9fBtrIRdZl1/yRyP3GgHbIzEQ5f27kiG2bLF840BfLZ3D"
	@"qWffs3rxn/3MXXcOlrxBTAEoXGIwOjGULBGqpxjNoOvrvX3szHt79EjSAIQe8MqA5VekdvTZo7PHZ2CSNw7DiYUjnESGKEcxuHBs"
	@"TOy2T9w78APrFzZ0xj6w+ZafeBdLYeos15q89dVylRcfAK5YzXIlKyMuqcsGldKsNBMIjYSICIE1d2xGf6klpk4jszY6fXeuYR8c"
	@"HCMHp67bcsiTcYKGKMDQz+3PvI1vF5jtlzae8l4KfFdi2M45ZPmaTvZX1GAp0AEM3gJOzt7ELaAFfAdoJooYjOA1hdJ5E01oBhOY"
	@"MwvQ/JTwRoSu/EJnduCeNT239KupgwMjE9Itwx+dG3lNzfW70praTNJspx1N2mmnsZDMTsXzsru+4ZO3rv+zuyu31C1SM49I1Cs8"
	@"nUSGFFSjwExUCVoQzwzj4LA9Bk8zMRiZCowaq6bq52tc/fDN8cZS6tXUm3ZgZmIUJ86cs1gk22fWzNdqGIibkKRRzJx1DJaaVlb1"
	@"llaVzYxLDY+VVwlkUY6UEOFFHOlIEReoUY2gpY743GOHP/+CJSO3pM2Fe/pnf/Undm7vERgdmDVEzYshMpMwzaUBqMexMz093X7u"
	@"9JyGyooZNjlA/ylhi8MDgSIoeyJpEE0HkfZDo7DEESB5ZVTX9s9pq9NsTjVnVm1dFdUiU6W5gpY4WDELP9/95xIV2aETEzICnZGm"
	@"3kxRx02ffqff0Out0+MJsTRitdJ3/JGX0rMdg4Hig1ajGSS428jgIAz8u9GrYRCuSh/wTeLhXu1TLYtjMQfvWpMORV5VLNMNfLVv"
	@"F6DhwjTxjrXh/tkDp9HwpLNM2Gw5S1iGYBFzBh/1u7E71rUqPjATkHSkU/gkUYfSSG1415q4Xm5Nzut8Csf+W9ZGo2Xv26QpA8KJ"
	@"1o3HNDETmMCoSmjgWEUOVzdhh1buqfb191T7e2sbB6JVlaTX6xBru0d9SUmJ6AwmAkcJr+5MwqayGkwCQNHo6OH74r7FozOd44tC"
	@"MShXquyaAyMNN8tSmKaAOqd0Zmpg6qJwDcY7/mvPn5mak12bx+qcW1fzq4b6v7l3ukUINOyQk86ESu2iqz+6uXbXhvi7x1v/5Zm5"
	@"Tj53iZyLXAmq2QQul4mPKcbY1FfMbhsu/djta//cu0Y/cs/aE6fmTi4kUbiZKZKqX3vblnKp1O8Gjn7txVPfPeYMhKpbqat4r+8i"
	@"3qoDKQLAuRUuAzdi1z0KhaapwcM0WlMaeeea7Z+5o3bHaCNqRLDIRJ1LzFyJw9vXSE3SdjuZaWXtGFKYLetCFOadWRQa5HABjcKr"
	@"UehcqpFIl1xr4K61OlZONRG+ZgAwAyneYBS1Ts9QtbevZ3bfOBMjKJr1UcSy1nrI+cL4XAbc0G3rFst+GV0lAUUkqdM2E3NJbc1A"
	@"bdNqS3zr7Hxt5zDXVjtoSx6BCZFcEFgsW1miZduhAoZSJSB4zDF1SGBxf8+GD9y87RN3jLxr07oHd6y9b0u8sa80WKn09jAixHd8"
	@"mqQpoA7CXIPSNMgsuuBg1CxysU75xb0TYSeZK/YJMRPQeuh3DPTcuXYArdZsR2k+EqfwYoE/A5GgSTx2YuGVI407tq0d4Oz24chc"
	@"72OH5iwk58GVmxmMkEgkNvvolt5d63p/98XJPz2RhLsfi9TislPfMe+XalzGhJlF5u8Z6v2r7xn7G+8f/uit1ZuGsGvLqpm2fHX/"
	@"lKeDagTOHJiae2W8fMaOfenlfX/8PBtidLBws1boLPJSBoDoDd/shqHFoKBs5lU9JUMwq6oCrEvfzoG179g2evf63o31tM83kgZh"
	@"RtcyC3DkJtp9dwzfesvG5ETz5LPHzj59eP7ZE8npxKchjGg3vTXQZ9BojWCApSttXpIROSDwK1C9pS2PgKrQDIt53kG0jAFCAVOl"
	@"SDSfNkbuXsNUj37uJSTqVEw1VEAZ+MawDOjEFGJiQbwwaDoqAKYEI9ILp21Rxsr971vXrMx2osW+eJgaWQBFKYWZIHy48ppjjkgq"
	@"rbsCl0Vtr06oLm0gPTh+QFeDdSe95qwcR1ZytcgiSxKfJJ1m0lhsNufmO4tt7aRI4SQiRQzwXfUGaUF7V9dRAjoG4WuSO13bZjQS"
	@"prprtPJ3fnDXu7YOPrf/6GcfP/n40c5Li2kCOHoh0xABQYv45RPzM//p+V/+ka13DSU/+46B54/O/+7BeRF6M1Mf7rGDmhJAxdkC"
	@"Sk+dUJ+Re5ujtFPf8anmKGERo5kpdpb46bsHPnLX2i21tNI5GTWc9Q4cnW8/f2I227cmaBKnbvzRk+OPnswCGAUiphqZaLZXcB25"
	@"sLeeRLprpNF/LVw9y2DtZqZQWGyV7b3rH95+80+8Y+cn767dM5YMsOk6be2ErNQTnibmSwAETW03rWX1qHfHyJq7N2y6Z2N955BV"
	@"3WJzweZ9jnikD2It+ab821kYvlp3p0uvE4iYzVDePFDZPNBB2xmNFHmt2ZJSTMwJRGI3j1Zt42jvUO/8yUmNtDTS6+cTA0wcIEtb"
	@"yQZXiwZuX9+stM0CAz8D8B5qjnRgAksFaUm1hg33bInXVOdb82rq1dQoUBGjC/OcpWGsabbagRDzA7FGaDqHrYjIJZ12xye1oQFv"
	@"KWBqTM18oJ6LXNQTV2vV/pHB2mC91FPx0FanY+ZJOqEQQkdSReIkmn3mBHJwy4pcBGCmHpQ2vc7MSacdx6Xbd2378LtuX9uHk6em"
	@"pxLrrhGGSTuFJ5v67MHZWzYO7ejXNWP1b704PZGQgZyDGURChZHhh3f2V2u9/8cjE5OJUsSZEUhVfQg+MIqDWp/hR3f1/d2PbvzI"
	@"DrdKp0pIOz2DB9r1L7zU+ed/cujLL80onNEU9KRRKWBECZPfAAoLicgK9/KvJcD51p/l132nG4cYL+MWd9K/ur7+rk2j965zuyo6"
	@"Um6KJqmnaQQKnUb01NS80dTMgZE6QDpxKqZUeO9o6uijqBK3S+540nxm8sgj+84+ewJNM4rRB3rbbBPeVpwfyGCkgAmpZn3vWbf+"
	@"h/dMYiK2yBAm5biwAlAo4GONaZKW2HFePfvalfTgRByVxtasPvXI/uNf34cFIUtmKSx1BgXcqtK2n3nH9NCiKRm4+CU85OrVx+VS"
	@"tb/WO1Dr6etlOSrF0l5cnD47oUna7hiVlnqv3nsPhalRaQoH50xMFaKWqSu7lOZMxaD0KoBAzToOm3Zt7uuvGAwmQYsHmmZ5g9Fg"
	@"UVSOxGmqrbnG3MTM/NSspT4W51ycqleRvvmeE//X463D85TYkL79+35JqvO39IwzID0Zw3xsWgMqjoOxu2N97Z5b13dQ+fKLp767"
	@"/0RTjYSnwGIxjehT0/uH5Nd/dPvu9dVf+9Nj/+CbEynpAz23eWdQYUntv35ym5Twc799YNZoZAQlkC41HMW8bYrxiw9t+vSdpT4/"
	@"6xVaGnhxXP/ghYk/eWHxhblOBygRMHRYBjRfbwSEVHMZym0Jpn0d5Puvde/e5PFwl7agWNEWkWI0Z0PbR9bct7W6e8gPRZ3YUvjE"
	@"vCKlQGkq6s0bPTQAPiJF1HGRwJxPGRZTjQKBixxdrytrh83xufmjU9ZRR6emgaRZTFbiIEryBn2XdjrqcYN71rSjDimvWpcw0zKG"
	@"icSBIFJAujRJm4uLfWsGq5vri31J7+aRWn91/vSszrXIIFEgSpMKB/asSurmzCI1Al40oZbqvaPrV63ZuG54zVC5VvGxJLQ09VEk"
	@"9aF6z2Bffah/dGRkcGy4f9VQ31B/pdojpYjCJOn4NAl4ICAb5GrGliFdtkgzi8ylHTWz0ZEhDx8FKXh4wmewFsBoSu2o97RytVwb"
	@"qPcN1UzQaXfSVEVo9D2stPdNtc4sIlBm4hL47rf/hL6lV5DQQMnuvDWARch44p+dan31pbMHT01sGRrcMjY222zPdzqkC5BQDyeO"
	@"Jxp67FTzPTcP3Lqu9uTeuUPNgMQP0Kxsb/Fjt647NN7+o0MzsdBDMi5poTECHb3d3me//LF1P3KzK/sEPX0HG5X/49tT/+DLJ75w"
	@"qHm6rZQIDOp2VBGBR7ZGnK0rIuMdchnvCFd8AHgdF/8m72wxBF7KapnL4c6fmDv63QMHv/nS3EvTbtZHjOt9fayVUsfUqIlGjAxI"
	@"QXMUoRLqiEQjRGBJolKP9bhJbT0zeeoLrzz/nx859LmnZ/aOW5IhEbE0BrQr8+hehgpgaR84MGXWd41onYlpkPM7RxRKMsmWwK1p"
	@"YhFAiCqs1akPVF0t9pK20/bU4mzvqvrgljWdxUZnYkGMcJGZWWz1m0dtuOQTn6r3Tkv9PSMbV49tWFWp9TCWFjqeiaiaqQpEqD71"
	@"Zp5mMO+AWOJyHPeUqv19A8P9w2PDvfVeRmz6dqvT8VA4uCwcB34CIhsOOzBOO2l9aICV2PuwuARaZIgDTiDA/4VGmKqlljKS+kB/"
	@"bbBulE67CfM9rqd9cKZxdE7EmV0CINAVPwA0Rpl4i1nQPwpddecE5ETTv3B2emGxUe/paafW1g5pBhWqmESRHJhtz0+2P/rAjrL5"
	@"r+ybzhqgFMCR6oD37Fr37JHxp8abAnow35l2QufUv3PY/con1j441umRdDwe+FePNn/pD4786aHFyRRwJcIJvJkpsuwrNPiWiR5r"
	@"VxtMQKNe33ygRQC4mB4QJbSVhUZd9I3Ds+OPHT/1vYOzz5524+lAeaC31l+p9CRJR83D0QVvJxbB91CqWilN2OLj40d+//nDv/nU"
	@"8T94ae6Zs36yQ++c5BQ5gf8s09q7+If4iq5HkK8eAMigJaaJL2/qLW+st01lWWZ6HiVZxsgDAyOvTDpJuVYpDVUsNm/SmU+csaVN"
	@"rdrYjrWujIXTM2jTITKvvdv63Vi5I9o7NjS8ec3I2pHeakmRenh1PsN+axIzIPIJOqcuomhkRtDUzKt5D2/OUJZyX09trL9vqF7p"
	@"rSrRbDepGotQJFDOi8GZGlJxot5LjN7hvjRNDCoCgWS9ZlKY4WMyeAsBaAq1EusDg/W+Pp92rO2bh2Zah+cl05pZiUlSoG7LyKIk"
	@"G5pHZhAzMIbYXCeZazTVJOg5knAGB4UpI3nubKsn6Xzy/m2PvDR+bLETqFOCHHAE7Fw19P39p4+3fK63IwI6Epa+f9T96o9tumOV"
	@"TPv4Dw/Hv/SFw7/13NRkYhqJhh3s7h58KMkkR11IJjWc72mEkIPrkg76IorCIgAsd2tBvtUQFpkChZgJFrR5fHHi8VPHHn95/vnx"
	@"9vTCwLoBVsRgTpxRlKig5J+aP/Lfntv7W4+f/OOXF5+dTKc6ldRBAl0CNTg+W8bQllEi2xW4zZe8VLKlVpBlipV9UX3nWMd1hDAR"
	@"UQjoxYxwRmemYiqZ2n1KdHwSl1zvQF9ozS7ONdHR2Gj0qU86kvRvX9+3aWzx+Hg634YCG2T0nVvHNq8eXj/qqiUVVU27siyBoSFX"
	@"ZkFYFQgK45ZxFGRqLeGqG5BammrqSlGtvzY0OlgfHoBgsd1MNQ2UrlRAGUbHTpBqUh8eANTEgqxAVsOdo1FJIVURFkgU4jUplaU6"
	@"WKv11Wf2nV54fto5AZ0CcJaPU8LSuMvQVUHB6i0G/tc/FW/yzOQbeG7ZF3JdHkGX8fdFgAvthyCMhNDzhwUlHSXTjOEzd7TMbkpb"
	@"oucOz9y6ZdWm1f1f3XsagUSJUHMxdLiv/vLJ2TlVyeKpg9AsfWCw9Kuf2njbmvKLM+V/9MWz//s3T+9dUHXiADPzgRU6yH4i+0zI"
	@"6DtkSXeue2Z57urk9RUA3upYqAgAy82WHw3LtsUt2wcAbUGbh2ennzq59q715fV9HUvFRWYEpNrpfeoff3ny68f9ZAIFGRER6dVC"
	@"Zngh1bGt0EFUFgAoQf43965IOq2RXet8v5mqCS2oQ1GV5pQEjWYCmFOzJE2isuurV504TWxhZgGpRoRBTaQEieKoWUJpdW14w+Bi"
	@"a3roto03/8j91ZsGpeISTcLecs4GT2ehDxMe9pA1Mgvk3XU1LleQF1n276rexEqVeGB4sG+wrrSFhUXznhSBgJFIJOJarXa1r1qp"
	@"VhIoJBd1WVbsIK9ubGlBQoTmkXqx3p7a2k2b5ufn5g9OQRla5Bn2iCFcEgiKVbzwuFzoyi9LHtCVuuzS2FLoGOXRnnTCKCMgD59V"
	@"Qo4TUifLLgnVqEQYkkl4CtToyAWzl45OffjudS8cnBhvJo70GaOUzTY6U51OQgSoFmhUf2sPfuVjW2/dWP/iSzN/+/NHvnhsMSUh"
	@"0AzqmSdVjExUaICgbBt2D4tqu+EDU6kt35Rf+d7/Et76IgC86dAgBFl2Tj3iNbWBu9c2tU2KmlZdeeGZ08c/94IkufSrhqdIcf1m"
	@"GwEVkg3ySOtoZV1fddNQknRUaLTIEKmAkrquhhdpCKu8tb6+cqnUaXcW5xfhLZKwI+ZgKImLoyhxaTNplKrx0K7VQ+/aWt0+1kmb"
	@"6hVZ58nyzWm+1UF6LiwpmZ4CERRmVLVULg8OD/b2VVvtVqPVUGgkkVC8eTUt9ZarA3UPZS5oc84ZWdpjznJfSkoIETmLU5/KQHnL"
	@"Azeb+MkXT0iCCM6ZZrtTotlQKZ8qX527Kt3ZjgUklwVGFDUnTrPtXE9oLn9JI0zMkRYgtiKhy+6AiHl2kA1dxYEl2OlmIgnWrlvz"
	@"3Ilx7yKnBmhCznU6HgY4oKdsCWmbzH7lQ1vu3lT/19859ctfPvHyoo8kUFbFgBPTCFYvl8tR3NQEoiWT1PTWD97yF/7hT1ej0gvf"
	@"eyXTgrwh+/tFALi05oSI1FJYyzrr372jU0pNzWB9qJz47HOz358MEJGw+wuAyMVgrzvf31U8AWACQqCWaHtk94bEJSAojoAzKulz"
	@"vTHmq7FRFFX7+hqLjcX5BQIRxadeXGRBJDYwb8NEoL7DCFOL09OLU7WBuoR93sxNGUBCjG8I6ThnKk0s1/I1CZKFgSrOLDXfU63U"
	@"+uulnnIzabZbLQJq2vKd/pGBnnrVZzrjZE5Wg/N1SXIyVnoTJxY5E42sZYstSdbdurVvqOf0C0fRMo0j0BFC02zAGhAvVylroAF0"
	@"gGMOkHKkqrcSvJpZKQLEvGV1CtSC2pqJmdqSBc6N8M08CRFnNOdUFWaOcnxytrenNDm72PY0mmUL5C7jl4I6kqb/wzvXv/fW9f/b"
	@"nxz8l98fn9I4IgjTTLrO12KuqtdWrxpJUz/XbAJwKgphuTTXbr782MHJ49Ow67PVc0mf5cLe1JUSCoXePLWPt/3Sw9V7+he1EcWV"
	@"8il96u98sfXKQsRSYglpQQkj4F7sOpL/xlKKu6RGA0AQiWlatW0/cy92V9vJAhwVFBPAeQbKnWzy4X0CIoqjJEkCxTYJ0sGDEjSz"
	@"MtFg815gkQFg03XW7thYrfelPl0GQHq9RyGw7Hb79N2h4LkODxSqKkXMMroBKlUtdk4TnT87Ozc532w1e+vVDVs3WaRpEE42Qcae"
	@"vZT+n9eBVSrERRBRc0QimpJRCyOszn7/9KO/9hU90er+cok0s1Ryau+rMScWQMWBpIfBKGYl3fDQ5m3v3zNzZurF//SkP60Wqjho"
	@"r9n7tvS9a3O9v0yNXUOx2GhPTC+enLKjs3p8sT2eqgJB2M3B1CJvalAxIdIY8JSUziwBQDoz5wKtrdB7+6HN9b/4ifv/5ee++8Wj"
	@"C+pEjGI+QVYmgj6iK0eu0+74TFEudOCcaU4bQVmx+15vHAAuyYZWdD19mctsqtkgUWzBT3/v2MAdgyl9WWXupdPNQwsRI29hp9Qv"
	@"6++TF/Lcr7zvfo73zxTT8/lnAHIbBYvpxBOH1+64vUNnSA1UiaCQ0OcwyVRS6ABLOolkdNYaeroIjHCAQoyiQSJALKOZpro4ooiY"
	@"2NLNCFNGeZ2m+ZKDDtter3JjIRANLJVBUgZGx44ldOxfPTS4akTVx6VSat4H1gKYLOW6YYOceUG0dDsN4tTAJJvrmoPR6M/o7OC9"
	@"o3f+zw8e+ea+vnqtM9c488zRzqGEjMSgVMtFEq7w06QIHR4IqCKm2n/n6N1/5cFGz8KGaFvJyWO/9h22Izpqah/ZNfgPf3TXWkxE"
	@"RkTwwiQtp2l/O5Xphh2d7jx7svnk8fnnjjSOtq0BxFQXWm10QGxIDWbmYWF+Yi6bKIuarerrecd9t/3T3/ne104siKOZqsGDhogG"
	@"IoUhVZ+qD708mFiWjni6KIgGZ/od110RcAm/USEI8xamAMiQyQpg4plT66d32ZD0JqUjTx6DByjK8zM34npFGy+hX4I6oxdCObv3"
	@"7Mjh2dKOvoafI9TMg07gaRYgNZoPOSM6tYDaYOjnQzJVMDOlaRwcfYD4CSUWcdK9Dcyo2zKCpVelNT2nUs6nf3YhqlWzXlLGDpdB"
	@"RowUo3Y0EYlczLYlOUdsGEAsadiEf0cgxjhXikdgzmhEB0Y48ZYavPDU4nhtT+2me95ZjkrlDnDGv/z7zx/6vaetFVEl4NAuzjVc"
	@"nIbwUg1glnO0qQHr7t4y35fONaYrSVLbM1re0Nve3whaWgMVN1SlLiSJ9AqZpt6nFLIaWb2OHaO19986Np3I8Vl95KUTv/vY2SfP"
	@"dDoh2hKEqnXp/rJ+qSLo7cDUSPt3X37qxORiifTehPQkKJmip1GAhNCwTG8g0lDOBUSoihJqesPQGKzcALAy4nN3h0QzfcDG8anF"
	@"wzO1kTE7lcw/NwHA5zz7F4aNlf3dXy0WLp9SMmitGERE5/3Z7xxcv/HORSfwqQi8U4U5MyInUciviuR+ykRBCZJa4QVDlifMcm0a"
	@"orgUlyILA1hTg2acnuwOXV+3tR0+9pJ44QUNe8tYTINPyTSLSToaNM2GocYAEs6aR2EebWYBxXM+C16U8Q7QADN13kN9CtBFlUpd"
	@"PTo+aXdaEVy0qnLTn7u/tn7o2X/9VcyZQC76bHQbXxdTjUNgPl9TdEDamWlVWV4wF1nc04l9Iw1DcwH+6NmpcmnfrtE4abUWOulM"
	@"A+0OVE0cYsdqjw30uTUDvev64/fuHLnzpnV/vD/9zW+/dGSqRZiYD2peNHhkoptKkwC8Ezk93wIQMfaWEiBiCIDECRRUNQEE4kGj"
	@"F4gLzh+RwtE8rCP2ag9kYUUFcLFur4sfFpLW9BPPHr/z3p1H9r7cOLEIwJDinPQvV2K/vg7hhTg6HwDs5s0o4PxzE407xntuqbVF"
	@"gyoXs18jILQMOLSUpZPICvYA3NaAzUlDZm1KcZ00GejrjaLYe8/wEraU478qJm65Aw19ke4vnf/bkveJc6H6ZbjxPH6QBgt+J7xS"
	@"ttmcCxfDSDk/7w64Tk+hItIwLdWSUkF1GfNUWi77FB3fWdAzox/ecnf0gSf/xZdt8W1Nji42eJghXYKwGgk59q39q+9ZPXzrUDqX"
	@"vPD7T6WnO8JQo/EU9F8+NlEOIOC88pVl03YHxEAZ6IlRH+gdGR0tlSvAojHSrIFoGddr4HwFFE4Zgx0RlM21jSoSmVfzSA2wTn5n"
	@"BFB4QszM4H2md5QAKiQg3qldpVFKEQCu7Wz+IgrkoCEFbwSCiqH5+efPRjOc2HsSbaMTC3POLgzIrt/sg6AtVUaBfCX7Ex3a/sw3"
	@"92/YdNtiVRyjyIMUFVUIIC5jv17Wdw5da8IcJaBKNAfokA4xTSCuVh8084FoE4DLRKIMryHt3b3LFybm5ze9RQxZ+AndBIaqIiz5"
	@"qhLMxWdFTIOupiHsmfmuz1U9P/X2BFXFTIUdFzSiCSFNCfUONBEPgRoNsZ3145s/vL05Of/iv3nkrZ7S7lu/rbIyKFwaPRWmDtI+"
	@"0vzur3x5eM/a1pmF+b0zJJQUREBihLi4oxRJSTiKplkXLWPLM+uAC4AlhvEGxo8QEKGZDzfG4IIom4JRLtuZ15PwloFNvbkK/Fgl"
	@"XlftXVt1q+pc3Vfqr7pSnIDqTdoqM830zIIemfKHp1qH55M2okwatRvlGVSCV1jV/TYp/95wJnQjBoCLuqC2lMxn4G4sHp5vPzs7"
	@"t38qe83l2yaWS7S/cR9oRVYBy/Zqurr0AbvpKdI6sDj31JnB926dS1saGgtBBUQMlu3un5e5S8aRbEangYpZERuEbFta6e8r9/X6"
	@"tI2Q/2e7AEut/2wtNZ/ShMcm4/Y+tyWyPCrkAjD5LDm/c9aN+gZA8tlBYBqggWqW0TlIBvnNX9vO9cUSRhhBJEZImFhekXgyNhVT"
	@"Azzh6DTWM8nkjk/eeer5w9PfORWRPvsaDtCMvoavfqYujWM7F8+qUJJ6VsfPHg9BNyTsCh9wSoYECJvPRjMLg26YMA3XThlw/XRQ"
	@"Et5gal0R5dDPC5OcbuQATEwAS6EQg7Fa7n33zvXv3j5602h5VZUjpageRbHNx5zpK3VKTlKB99qCm0vs7FzynVda//yrJ44umpOs"
	@"9CQZEKgAIA5qriumenm89qW6I2/zRd7wrxd7AG8+NzLmq6aARYZU1S/66YMntelv5F4jz+WzIElFc3xuaPtqDlVSZKhNkXMysq6X"
	@"lNyhiSGoLHoaDM4oBhdJh+nw+tFyX0VN84SI5+3hYomZYVlrR+Q8j4wL6Ilyh8oMLmJdGbLwC/nIohusss2zZdGLS6rw5z3/QQ7G"
	@"chWzIDezrN0OUMUAdbTIFBFpXq1aGhgZPvmt/eyADpZxcFomWXb5WUDswoKP4a4K4ACFhIKJeQkY5NTCDrCRGmJzCJZdoVVvmVIO"
	@"zcKutizBv4guYyeycBIGAwTE0oXZ+ZcPnHz0mUNfferQf3/i4B9//8CXnzv62JHZl874Y7N+zksclarEgF9c5+Zv27Z6/3zPk8em"
	@"ouzNWTK9d7T83i11bSeTLU9GIpdxAreCeJSjG0nz61L0vtGFQAIpDn3/xSspK3TNwkaXnyJThaOf9Me+tHfrp+/W2KuZpwttc9Wc"
	@"nDEk5rbUS8rbQeqQNYWU6GjSM9Db119NNSGgquf58e5ft2VXZnnuf+4w4I2fTLNz2inZH/MK48IR62uNH87bDLgAekSBpoJE6MyJ"
	@"iRPCG53NJQuje9aufnDryT/aH2RxssBkV2mrfKksMMBnqKmsyb8037EMdJ99Y08J3TkiFZgXki4M/gUoAYR60Id7BNLEQSOYh/dy"
	@"zn3rqB1vtvPdv2Xf/2QjQqMKjFajLfXqXRtK927s27l6aHY23XfojAPM6OnE0od3jPzjH9mytbfxzMSWX/zNl56cbCkiY3qZtgRW"
	@"kEd1Nxrp/0Xn/xn77dIqKYUCb7yC4k4r4maRIgQoydlG1CPDN63uWFNJ7zWAPruUbbRuDplBAYPuE8NKAEUdvLM1W9ZLWbS73XPB"
	@"pej2dbv5vi3rBb2K832NOJoDKF8lIbblxcJyftNXffiXqgU5bxSx/M26UpVwomIWVKKBDuDKpWpcOfHNl80jbKgxE+IEL6CguIK3"
	@"tqsE6nJyIAU0KwVMw8frKZcEaqpZ+h64o3IkFp0oJDUfQzyd5rz/llfXTiiINNQBAkMERNkOBYSBockBhIMTxxYw2dGDC+3vnGj8"
	@"0Yszf/zi5OeeGn92qg1EYRpXMf2fP7zpnWOpzZxas3r46HT7O0fm4ZxpgRJ6G2izK59jXm33p6B2WVC8kcrYnJgzSBEilzcMoIEh"
	@"QE5++UD7memK9Kq2zXyq0GzhCpaLo5uZQahiZqpqqWcOROxoOrpmVbm3kvrEsNTNf9WTcM7I9/wOVaCq1G5W/qrHPuA5uczBnq9s"
	@"3P21/KVes4hAPknO1pwuTChEGFW8lDzFUiARJIT31JLIoi5Wdw33bKhBDdksVK/+o2HLQWCe8IZsXa/7dcU5FznrogTgI6QxjBQH"
	@"g6WaJjVNto0MxuXY1NN8mGzEMABtRi2TUgxTNYNDJAYi8WTqREUNVDj1YemGqYqBESNhTMZNuFcWcLChKpESSh/oKqZnW5WeSrkS"
	@"KbmwkAJQ82G4c4Obu4pemMtsZRQBgOR7sKGL4cLTKbiSlCOX8IpdlivPnP8CDm3OHDkzsGFYq0ypmSBvJgvQXeTNM0hAVQMZP0VS"
	@"831D9VXrVidIKdmY/bxu/nKfS1JEuuPfc68Su7j+V82eu1BOIMjXnPcWXMr7rQsRZabomfPcZd+BgQn5PHqiTCeZyxjsIiIyU1jq"
	@"GDhTI6OpCrRtrd5K1b84O71/wonL41L+Ja5iGZw/AeFDlOKA6gkrWFll1e4kmrXOjIQIFfRqvYb76/KZd6x56N6dzahy5Mx0J02N"
	@"Oe0c6cOQxLB2uPaBnRsbs/OTnUQkFA5Bpy18+9ghIlIDIQLzYqZUg5IWhT1m05ylEGY4dqYxMDRmfes/++T4f3jk5LwH6Uwvno73"
	@"uhFLd1fRX1wa4NqVDQDLsEA5yw/N3BWFG1/aGHzZLpQAFEZ+MZk/PjGybbVUY1MV53IqNmGQ6c6oh8Gw/6owWOKTUq13/eb1qXhj"
	@"l+l9ORHyuW562U8yzp9lwvTL6gaeS9/f/UNACcob0sqFD7n8l7o8EFlhsSz2LBsY8HwLa8+B+IiAmcCJj3pLvXDS0bTXVdJDM2ef"
	@"PBlRclpZyfbPruYTEAlioalZvVb6m3/zp+u1nr0vHYukFEidLFfZDP0fEapaDfjAutIvvm/9X/zYrX29Pb/z7X1ff+F4O/UGaGDm"
	@"NrXsqqAsbCw0exx/8IHdA9BjE/MdIHKOmim5iKEEMfOeClURycY/klVf3XlFiAVCnGn5rz9z6vcfO/7He8cnfEgT/HXfjL30AaDo"
	@"BeVs+EtP4TIgZGHdaySEOFOFp0R+ttOYnl+7bYP0lDqWMpub8Nx1qyCn4hTWTFvleu/mHVvUQUUpzJCay7z9hW2fCx/O7h80h39T"
	@"mLc9u67Zlt/O14eJv2oBwfOWzkLKem6XKQwDlhccQbBcYaZKeBFEGg9hcPyZY3N7J4YHRsrlqDG5cOZ7hyXJIJZBRhmXiCn6Ip6j"
	@"bAEDdA5RJKVYKhU+99z+mekmQCUt5+gnMk7/sum7V5f/2gc3/eIPrL5z0/DvPXL0f/ndl56abpOS9wCNGQjYaOIQiCBweK4xdWbq"
	@"z3/g9vs21A8dOTOVhImyOgPgKIk3q63uH94wOjc9awo6oUUBqZfvk3fVYSCUBmXaWyoRQCLl21Nlu26wM+7SuuYbwb/Zsj/x/FSy"
	@"sAyf6cwI1dytp2db7cXW8I61aTaZM8DyTU0KTUhxkmja1k51uL5h2waNTMWHB01NhSJBcf4cYuf8X7lsnJxNgZf9JgN+P2crXsIe"
	@"5TXH0n95dbVALl9aWFYmhOTzvFqk+2pdceTznG34sxoCkkCpNI5x8OQfv/D0r31p8otH/PT8uvu2LyTN09/cjyYCCnQJMXs18x8A"
	@"CkmdSLuVvPjSyenpppAKhUSBINYgpNB0Le0vP7ju731k7YMb3HRS+l8/f+hfPHpm0khxmofOHEYKIgNYi9GTMaPTrc6xAyf+4ge3"
	@"fvjmvoPH5o8uJIyhKh5UqoGV3vKmOzaN3jy2uNjozLYEFQkfQLLcP2gFGU3FAEKc0QBvRcJWBIC3bnIerXzXExSH6bxDFUblli1Q"
	@"w6mR0jqz0EqbpU1ViZyIszCVDc0XIQHvPSM3tm716PoxjVQlhVjWHgmc/eDy5PqcnBrn/cTkXOJPu6BI6VYSXeee9W34JhL/C9Q8"
	@"bWm28erQT+uCj3JoPGmxJ4xIsToenvjqwSf/1VdcMxZzc4vzIw9sLI9Wzz52ODnbBsUC6SkuFwLoTRUEuaqDmVOFWRRJ0N41OAAa"
	@"mYqBQjW9eyD+R5/a/OnbKsOx3zvu/9rnjnzhldmOE88IFsQ2DXA052C1SsmDqYYtA/OMPKKy6Mm2P3Vs4qceWPf+m6uz4629Ex3P"
	@"SKg0M2F7oXXq5ZNso9VsJwsdUpXKTNfVmQTWQQcIVV2gt1OVcKB4XUrF3AAtoGusGrgEdWDmhLIET4iYmap1FPSyGUGyXDo8/g4A"
	@"L2/dkfnb8KnsnFy7GwuXemLLZqUgJJ+J5NIrFpovcWtitn7PSKne2+l0KBnsx3vvoYxdbbh/dONYbbCWWGqAMAo6M/mGb87qD6Pk"
	@"cMhM+9EUy/iTzST80BEwCdCtbIAbKCuCQm0QtQyS4cSraHwBga0spyvN+glmyFg/mZUB4b9aBo4xmCMB81RnXkDP2OCcV1JVQrMc"
	@"IlSzxCcjbmj6q0ce//UvuXlXKcftTnvw9lVrPrzT+qRaqpx95KikYjTma1NXr+KUpa6nmIUKzzJeNhhKIB1V7Ye29f/qpzbePdRW"
	@"s68f51/73UPfONumMM2eFxWDIQoaoRXon9mz5cx8s9HpgEF1PjZRNR+Rh+YS3+z84M19D26rz8zo8+OLIDTz60La/PRCsthZ6udl"
	@"yUEUSKVCHpLRjC9t5y/bQCkCQGFXvWUOury3S6MgyCgxk7sGJDZHQjMMirxannppP1NWRecuLhAeLGs+5GCWbCXW0F1SJU261P5L"
	@"yrE07/vvWn3vzzzEHrfQaiaWplBGEvfEg2PDI2vH6qsGELHjEwCOTpbAtbb0lsileZYl+2DWeM+jlgkVSE1oAL2QPpDSmYhBYHDZ"
	@"Mqpk26qZuDwu3APojnwk54MNWwbKQJdmYXiMbGk3u4sWFGYEzhzojICYCxEHCqNQlGaqw9I//Y3DT/yLL9uMleJSM2mVd9Xu+8sf"
	@"SUdtvr04vG506qWTrROLjqI5F+FbF8G8tIc1v9XWZc5jRvRHwttP3bLqH3x842Y7haj0pWPx3/q9g88uqAhSDZfSwbJtawIGP1qJ"
	@"/szutc8dHZ9PPINbh8AyAlYIXjrZ2DXYc+uI3bVj6Mxk+4XJFsTRnNIDiEgL69YG9NrovetSSfxM4phzdb/K/lzh/S8qAFw34Kdr"
	@"LgB0W6AwOAMlMiG8h4o40Zihucluj1ouqwtg19cvc7OyjBU7Fz/PsmIn4ugIkaAnJUYKQsce4kg4WNlu/el3lXf1WwX1kcGe/mr/"
	@"yMDg2NDAqqGe/h6UxZuaaXcby2AivDAA8FwUUHdL1lFUjYEj3jQS8QFcgiDNqCpBNTz4FcSZ/qSG79CNqMuAPFy6PZbXQYIu7YNY"
	@"4KrJJA7C5isFlr8LzYnFICgdYyeLTRBCDObTZLQ0Mv+dE0/8+p+6WbDsklZn+z3b3/VXPpRujxZbC6lZ3Fcutdz4I8diW5JOvGru"
	@"i+e0giyDhDLwWkQEvf707WP/349vWtU86iqlPz0W/+3fO3SwZSLiLVxgx+BzqEFO2ICN1Z737179zRdPLGiIqKFMy0o6g7TMjp5e"
	@"vG/HyLryzJ3bBg8dbx+Ya6vEYQYjiAweIma25sGND/3yp/q2DJ78zgF01N52oLzu3d1b22B6rQ2awt5OG0mgUegcLI0amJpPeyA1"
	@"Ue/NNBE10inZ3ZmF45u4fRd3grN0XyEe1JA9i0IUYnRkJIyyBFpMqF59qom3xPtEvU+9ea/m1VRNvfeqHe3bNTJy56aGNtropFFa"
	@"qpejWoweUec71kmRKpVdvLwg9/4gXdbqWS621f0jGfayvBkjJuZ7pdQX19TiNA3sjyl9ZGmsIM2LeTFVSiJOiUhNTAORXWhJXXgp"
	@"xCBZO8FMqQpVBi3crnyBUbMNATXz6ijOInjLEZzOgYJUTRVOSe+TVeWh2e8cfezXv8gZViq9vpnuvPnmP/jdL3zsoYenxs+KkziO"
	@"Fm1x9X2b4s29aWhgyKuvH1+N5qd0K0SKRTSX6qdvqv/yD60bah2NK/F3TpX/zu8deaVtcJKCgDjAwRvS0DOL8tHL2rrbUFNny8U1"
	@"g3IEjfSgudITs+m/+8bpJns2RhO//NF1DwyUoB2IKFzCnMQbgFrSacX1XpTorcBmvLGtADbQ65utiJmilhjUxGgQ1VR0zfs3b//k"
	@"XVEPxp86uve3nsFkanAh/Q8dCbus5zvf27fuhCLPuc00iLhmAcvBelGu90a1UtRbKlfLUcVJJGEqqqmaGT3aC4tjH9zWGfSJJRR4"
	@"S2neckCQCM0g2feyV5O1kmWlwDmEPEvLvQQUtbjXH5rpWDywfk1awWw609bFVDsluigVk8hn3AVm0JQEI8lglq9uGgIA4GkA1Vve"
	@"AKEJqNmnMopCHBRQ5wSL3nVUqtpxHoxpTlQVqTlTrxSM9Q7PfvvoY7/2p5hgpdy7sLiw5aabPvs7v7tr/c01DL9w4sjXpx6P67H6"
	@"xK0qrbpv0/FDeynnKClcVe+/PD6qM/Me968p/+1PbBhJjnYqfU/O1v/a77+4r2VgKdXAg52RuzmYGszRTGOjAZvHeoZLnVKYpuTC"
	@"AHkAAGim6oSf3Td7z776j99UubW++Pc/sunnfvuVE96L5DFblcCpR499/X/5fHO+5WdTiixn8LrIb3q957srgw76Oo4BgV4rF0IB"
	@"Kd7r4J6h+//aQ7MjupAubL3tbimVnv2N75oGuaqcmfjNsdBd3HXLES4CQyB3zCCSMaJ6FI/0yFhvfd1IfU1/Zbg3HuyN6xVXKbly"
	@"Oe6JJaYzpN6HuZszRoLEWnMlnYoaJR9atgHtTQFBamoUUgI1Ms7z/mYmkjPGWBdP00UEZbrLZhgoDU58ee8L/+bbiDCwbdWmO3cN"
	@"7lkl6wdb5XbLN7yqMMriDII4YTafPofL286hNrWw900a4GFRoCiCqgQEKTXTmocRXuBNSy6ePT11du/h3Q/f2VGvElTMBOZSqCbt"
	@"dT2jjUdPPfbPvoRxlFxvozF/09bNv/PZz96y5+ZGu72mNPZn93zihW+9Mp3OOXFtl66+d8uJL7yMFqFBDuEqPQx2Xi/IaBrRTLF9"
	@"sPxLH9+2RaZFeaw99Dc/t//ZWU8n3lKoLe1hC1NVIaglMQ+xEvyO0Wq91ImkO24KLSLNdToVEKNNKv79t069c8vNW+zYuzf1/KV3"
	@"r/9HXz/WiuDNDM6ZRrCkKROPnc2qRhOjLzB611AAuDg/ft0HYaMaEAWZDDqDbrhr82I9mWhMRM4mfDJ251oZjHTcS2iP2uU/1RaE"
	@"Swh4CLRilS210d3r69vG6utHKmt6o/5K1FPqsJNYmnqfaNL0HTARR084ZUIj4MwiGEScRAlIb4DLqIAoADTMNMV5M3p71X7V0sbW"
	@"uaeCOfUCADFzUbl1vPHiv3tEj3upRFNnTs48egLDbvWtm1e9c8vILWtssLQg7XbaFDqBiCO8dxJgLEvd4m74yXfHBGK0sI8rTFHy"
	@"VJFWlEK6cKDs8wUZcvVpj0UzLxxr3rkrWlVrw3umEUGjbyUjqE998/D3f+MrPGNxudRuL27evOXzn/vdm2+9teU7camkqd5a3/4D"
	@"69/x2RN/WqmXG9oe3LGqf8vQzAsTksfIq1St8lyVCw2npGN2782bH9hajydPTfds/NXfOfKNEwuRSKoZEliEqdpP3rfpve+47Zf/"
	@"7R8db3kwJbSjbgy4ebRccZ0oyHEik30mqBnkCQZNPZ3g+9PpZ5+e/uvvWcvG+C+8e9X3Doz/4bFWLExMgJxnllEEpUGh/pK6jmuW"
	@"i/f6rwCuYwubixnW0iBGBdqtFIjFIkl9OSo7zbXIhPlvX2Y3QBFQTEEkzrb91Dt2fPTOVjVpx96Ln/eJoYMkSIEh6FlFToxmai7D"
	@"OMJRYgVoKSmpVcwZIy+p0jIyJQswPesOnTNpmWUtoG63x8zO637rMl8oZj0Sjx8748+2pVRSi6qlauyS1lR68k8PnPz2geqWgU3v"
	@"2T1y97r6pv60Yi1rd9KkS1UJSJgxkCH1XIoEPgwYvBrgyqXO/PyJl4/suuu2FgyWGkydRRb6QQFw6JXiopJNd049dnjbx+9rYc6B"
	@"Ec2rruLg1NcPP/2vv8Fpq8SlTtIaXbf6D//kizfv3JG25uNK2VRB32N4/9Z3ffXU4zPJvHda6o97N9dnXpjIwFbmgpLuVTmty8oB"
	@"hsKwBDzy3ME/3LHt7q27/q+vHf6vL05FEqVqgoxtJ7TjS0nTLUyXvcGgYTyitqqXm+oWQ0oR0UbOskQDWKGpoRPGzA5mLeK3nzz9"
	@"sdvGdveVhjHx8w9teuI/v3xGLSjNGF1XHpLI+UMKe127ojDQAkF0oQmEiAzOaAZzFBjmZqdX79nUv2q4EvX2d/r3/s73p544Lcxk"
	@"N6TLTXz5LiczPh1vGq+pDH1kTzoWWaXT9ouatgWOIJ1CDEgZBQVZgI4QRxpNaTEogKd40qlRQnDIQdgZ6XN4Tk3C1DdXUrsAb8Yl"
	@"/597oazvn3kjE5EeH5/4/n4d7zCCiCOj1DlhFCVx58Ti2ceOnnz8QOP4dF+lNjy6qqenN019O1VhgK1mYNLz686w0GYGI10sc8mh"
	@"bz61bvMm6yurehBKH4oQgg4AU7goakXjzx5bODm97pbtbrBEeGn7AdZmvnP8mX/1DUwZRAwmlKhcbqXpO+68u1arpW2NQNIrtafc"
	@"98L0/uOLp6TsSi7qnFmcePQERa5UDfhGzX8AdAzgVHKm7b/x4tQXnpv9kxcmmxknhHUxowYK+dLJhT946uikN4gQjAWp6Z2jPZ++"
	@"d1C9/73n5k62NCxnBT6/m+7bvmbj6onjE6aBBcmci2bbqTP/A3sGOrPj68dGD08nT5xpRiHUhAUPB5OwLXIxD8jrAB2vS/e1AgLA"
	@"9R02coSj0cwcVAwQP5ucfvpwPJf4E/Mv/+5TR/7o5Qx8aUGWyfSyhyUgVO+G8lBv7+6xmcZUpSQ91SoYiVHEqWY9K0AowkDgTzqj"
	@"Uk18BBFzqaPBOYM5nzqNLLTVs6xbAGboyUC0GbL9vOOQzZ3PZ9xYhk3N6oPUoQNf6e8duWl1Mj+/eHY2Xeh0kpSxq4jRe6NQkM6l"
	@"8y9NHfvO/olnTmImrVbrA4ODdFRVNcuYJpZ5/6zRRLiA8HdxvKjHvvlc3N/Xv2VVknYgUFHABA4QB4qYB2uloem9JxePnKFzG27d"
	@"OufnBlzf7DeOfv///w1MGySiGammbCwuPv7dR155ef/HP/EpkYgmSlNxJek52T79/PiLViJEXBsnvrofPuBAr5LS+XIYaEZ7GmWA"
	@"TeGC17OLbaXEOQuIMcp09OACLjalM3EBaSs0b7h/Tc8nbql0EnzuubnjTR8oeoRiIGuEYPbUHMzgjHCxwWiHzzTu2dK/eQCV1lx1"
	@"ZMMXn59cTH0O2RUYnCK6WNq81/E21+UkcgUsgq0kyuiLzDJykHneTBZKOpOMP3X65CPH5vbNMAcc4gr1f2mImEvipi4ZvmWN9HBm"
	@"atrM+mpV58SbQaBmdNn2ZWCqFCMsdPYd6TygJpIT4pMwE4W34I8zQL0EdH3GyhPePyzB5dPX0CbicjLlsIKwXAEG7PikuroyfO/m"
	@"jZu3P7DjzsbE7NTZ8U47AU2chDd1ruS8a5yePfPModOPHkoOLlYR9w8MVuv9aWSJJqZphhIygo7mxehMDCaR0+n2sW8/Z4JVt21N"
	@"IzUaDWKSyUdKtv5crfWOj59p7J+fPT5V7i1v3bjjxJf2PfOvvl6aNucczMTg1UIREMfxCy++MDo69s5339/xHTqGvvli2n701JON"
	@"uANEceJOfecVnfWkGHIqne7I9LzN7Cs5wMp1HQSWcf6HPp4AlKyp6QySRVMDGEBBBgUeXFv5yFZZ6MjvPDt/ouWNNDgzCnRxvDFz"
	@"YjaMaJSRSYmWOtqMx+KcvveOjfVq7/OT7g9fGG94n5+wTH8BEC3aDddHALhRhgG5BG3W5xAKnZiE5dEr/VxTQBODA7y30vpa35pa"
	@"Kunc/MLC3GJciirlSpDvMgtMa8ETGUkNsFY6ghp8ALKV0cADulzfMG8mnz/nXU7m3BXlvZBjpzshCIvAQnp2mk399Pt+7J/+zN//"
	@"sR/+1K7dt6rpqVOnFhcbqirOleLYRdJT7oldRRt+ct/po4/tG3/muMymw7X+3qE+K0knTVS9VzPQBToOMGVaiuPm4dkzT7ySAqtv"
	@"26Zlek2k29aCZrta3lyMyOTM48fcgpvaf7x9eO7l337UzcWSelVIHKmE2f/StHnf/pc/8+nP9Pb1etWAik0j+caJR+fYgGdVy9OP"
	@"H2ueXqRzWM57cU5F1JVptCt0YnOvm+1ohEAN0+yjOEAiETEYHBiuzjK6WLMHt/Q8tLk02+JvP7dwvOWduMDmE2Xz/SDsiCy1hxeD"
	@"hzsy1ZxaSL9/Ov03Xz5wYjGFUCWbwDhYWNtYfsQKKwLACggA52RWS+yUV8U0kB+QJfXe9Uj/zlXzWBRGyaJOTU77xPeUeiqlCrRL"
	@"pBME/NAlT6OB5uW1ZVi67v08789zKfWXC7C/VgBQmIHOiXX07t6bfuGOH+/RaLBWv+uee370x3/8h37o42vXrm02GsePHw80RHEc"
	@"u8iJI52wFTWOTp/53pFjj+9tnZirR7XB2lBcKiXwqSWWMUyY1yTycfO5s+PPHlWH0ZvXsx6n8FxOUpEpv9B7rVXqEy8e8xMdNmTy"
	@"maMlraSNzuo1G/7ZP/3fv/TVL3carSh23YGziExNTt13/317bt7T6XQkEvWwEr96+Nunm+M0VhnPPXtq9uCM5IR15+oanJch2OV3"
	@"/Ty/McIsbwjduxgRaGqpmqoFbjYwozUNBD3iTD+4vfruTeWTC/zNp+cnEs2pMrJFl8AXDZKmAh+0mJRRIvLsyYVvHpo70zYhUwkk"
	@"RCJm2dnNdZsKKwLACosB3bbGeZ2iK9p/zBf2PR2EyWKztn2UA05TjaQiTpoLjYXZBZ9qtac3ihxMVX1oTHR3tBQKs4w7oeuWQqJ4"
	@"nvvqxg3Lm8tLqeWraLScy62cXavQWYoa/IVbP3VP7dbInHqf+FTN1q5e8+CDD37mM595+OGHh4aGFhcWxscnGosLqkoDNVUYHf1U"
	@"OvvcxPFvvzz94kk/l1Z7qrVqX1wpp94nadunSTmtnPnuofkjk4ht1e0bMBzB4EQyDqQuGxIIIHKup1Q+/cx+tl0cVzoTja3bt/3H"
	@"//SfPvWpj69fv356evLIkaMiTlVJOudUde369R96+IOpTwWkiTr72pFHjs2fdJEru3h+//j08xMx6CzTZV8+s5FseePKUR2/CixS"
	@"ljWi6FJLSzt79/zoPfX1gxNHTlMzYcvA8OoImj24vvrem9c/erLzW09PNkEx0+x00HLKo6D7RcBnZH7h8ZCIEEhCmipUI8QAfMCS"
	@"ghkF4BVP3YoAUNglOEyvI357Bbw/BGIAI4UJqc1U+mRgy1jDOibiQOecel2Ym1uYnVOvvZWeSrlCCFXOAeuEpzhzFXmmf56iFs+f"
	@"14ksMW8vi4L2qo8cl9Q/kDSTHb0bPrP7kyOoE3QxSRNzifepTyul8qZNmx5++OGf/MmfvPeee0TcqZMn2q1WkqamQUnAMS5FadQ4"
	@"PjP55PGTj+/Xk4tx1FurD5qzjnrMpYe+/JzNelRlzf3bbagEowvDjO5mNJ2ZkZJoWh/rh0XTB476due+h9/zuf/8W7fcuufs5Nl3"
	@"P/DuTrvxhS/8kYioKoUujnzqe6u9P/ETP0GYCEmB4CtHv3usecZFrhSXF45MTj1xhnCBkyOImCGsmEGYczXZFT+r3SAUOjwu7EWb"
	@"lTdU3vf/+djgBzasvXXzzL6J+aMzIhQTNRfkMb0h7diqtet+6/FTj59dFOcyzlcDsjmucWkjPUyaosBIrXSAqqlVrP+WIVeV9kxT"
	@"ArQ4o4zSK9M2XdEBoNgDuLbsHPzJuUD4K/ghAIWaEwjpDZ7AzFMnh/asjzeW29ok48CKVnYlbfvx42dmxqf6h/r7hwZLlUopQmpp"
	@"al5JBc3YpXRbzp4tIstp/TMxxaCWpUoy8EMsSzBft7WtECdM7Pb1O0fdqHqE3WEXZKZMSVEL8lus1Wof/ehHP/rRj+7du/cHP/rR"
	@"wwcPR66UWgKopB2IlFycwvvT6bEv7Dv21X31navW3Ldu7OZVp/adSE/PxRaxryfuq6UqhKfRsgY0ul07NdBJi7ruB2+p71plU8lP"
	@"/8j/uG7LRt9J1o6u/c7XvvL3/+7/SlJVKQIyVFzj42fn5uf663VTY2QAnJNSKZbIoRShrwcxvHfmvYOHwmcVE83EI6esuyLw9/Mg"
	@"MV3a8LypZzBbs3Pd6h1rnm8cXFNa1dtXy2Q9TSJAoWqAw6Nnmr/wf353LgVA70NK6ru3u5sNAQ6WSL5BEvQAPCJEnT2fvmfkk1ut"
	@"4ff928dO/+kxCsNdFguwgqucyV3jwKEiAFzTweAqLh9a1sPxACj0U+nJRw6tW3OzRa2gx5TBtQ0lRtaxs8fOnjl2tqfa0z9c7x8a"
	@"KPeWvSA1M/NBPJ3wGc+1WdB/Pyd7Oj/I0Yznkw/yNWOmkGbW5yp3jOwqIzYxy/ClBlDCckJeSaj6pNOJ4tJnf/t3Dh86HMUl9Z5q"
	@"YfVZ1byYQkgRZ37R5p48M7f3zOE1ZfVGrXjfHt24qjpQX+zMSclliJZlnXFmxHGSAu24NXTbmC5gIpk8cuTQH/y3348j97/94396"
	@"ZmJcSFWFUDICQPFekzRVDetl4qGJg0VUJwqyVAEh5uHEzByMQMZj5zIx5S665mqcliwA+LzKO7P35MQTx7fuXH36mRNHn9gPimlG"
	@"z+qCbJAC4s76MBxImY02NOM8WioZ81LSDJIAcAZYAoX2y6YHdp4ZSXqlZ/MDO09/9ViYGYnplWT8f9UBXlEBFHbJCoIr3QLK8+oM"
	@"r2NGusVnTy1sGxq4a3Q6nTdHU5ACA01gWpHYp74xPb84O3fm+JlqrdY3UI97K5XeclQWUAlJTUOj3C4g3jlvyPv/sPfn8Zal11Ug"
	@"uPb+vnPOHd8Y85CRmZGjlEqllJIsyxpsWbaxyxNY0EC7i6KBhqJoqGqaqqagyhQFdP9w0VQz/DDgYjCmgDIYG1uDLVm2NVmyUlJK"
	@"qVTOY8zDm+90zvm+vfqP75z7XkSmpJScykF65xe/jJcvIu679wx7WHvttdLmF+ei8V/55OxtEFZ7y6eXTrYos10/bNj9d5YX+Ww6"
	@"e+aZZwSo61mWZ7FmTAACtPUNAC1C1auTIOFMRCdHR20ot7z99ewYZtwtu/Wak5d0bBw8NEyrSTBcGF1yB93/8rf/7pX1ywBUO7Sy"
	@"zfNMQm9ZlmWZjxZz9Q4YYbYddphp0sX3oiAy2swC9ow41SchagqivlS0gefemdZgUM37cirTc5Nf+//88sKJpc0n122jUWqIiIB4"
	@"qlAcLDJ6wCEaEGUv7aF9HUEn05pqIVFOBUhSDwZVbNvD77//tuU3YTr77EcelJjIRTFdfnupTsWrFwV6BSWAb0mpjVdn2klgcpzH"
	@"12Y0W+nFDz+6eGipe6q3U4+88zFGETWz+b5WoRmVEnRydWt0ddvl3uW+t9w7fMNhE2OqdROVvZUz3QsEWcP31xbzfR4VoL3/ZPdu"
	@"UUHASmdppbPkCIFRjFBtMfFWgEgS+hRjLDqdf/xP/8mP//iP/9//wp9/+umn1SvMGmkOs/muQUQIFQD4omN1ZD05+ftes3jngQvh"
	@"qjnkzR5zY40gRsXcYQYORoh5tQKPrZ+Z3uPf8l3f+cH3/6p6V5fV3DJHnVPvIHLkyNHBYNC4LopeneysT7Z8R1Scc9LtFBDMaO5Q"
	@"1ju+2FsZVqGeXtmaPbODsXktQFBeZAGcr+cBTlsczUCcgHM+XLL1S1cdkAlig/OBkCAelAWUv//Nx+48sfSh333yt87NEk04NhfV"
	@"IGmhBFB4lVkQFUlL2UlJIt2mT/7Sg2v3n4shjJ4ZZepDTBskbMbF9hLlgP0EsH986xxCoSZStxIKMdCcOLtaP/nB+0/80dd3+50y"
	@"1k2kTaE4Ugh1CoOIy12WQIHxZKpLgyzLJ2GSsCDnUqY3AnPnXl5rrX6t6+81yqB7y4U9CBIA9FynK4WLhBpT/tBdgs7uK5AkQ6hJ"
	@"+eEf/ZGbb7nlve997yMPP+xEYTASzqIgIfuI8uZ73ziZTh689Kg72LnxDadP/4F7r3Atko55wzls1iBAwJq+JDUFtScQNDfZ3Lz8"
	@"wNoTb/q+t73vV37ZCVSo4lJMpFlkAPmWd7ytkxXWqn0/vnZ2e7yd9SCkz9zYlTiht7z9DYffcSq7savDnkQJlybjL1554j/dv/HZ"
	@"SyruOv77S+4cxnZlnamJUnEQo9UgKB5iCotMEtL1e16z+jd//6lV3X7zjXc9/E/uPzMOmWo07Mn+GslpGQmDaGwiurVisE0a2Hpi"
	@"E4DzPoTUw811w1/mcvaVnxvci/U594+X8t56CU87236cAKEaNqpyY3v1xNE68zWC06itP5SoE2gGAcVEJc2SCz1+x03S8WJQwhr1"
	@"H6jqPPpfR/xvf6fMHQch+Apm6+13XKzDyXz13Sfe2kEmgJhTaBL6FO69XcUg3mfO+VDVk/HkxMkTg17/P/7yLznnjGx8qgROnXNZ"
	@"rML3f+97/s0v/et4d4/fc2j1bTeOu6GWmDYlLHnlJE+xtOsGQKikA6IDoRISYh13Zjtvv/etH/6375vsTLzPyGggMrILDuAP5T/6"
	@"x/8ge/mT4/ObNh67+gNP/+aj46c58DFGFzHj7NA7b77h+26vDnCaW6lWhi0WoX/6wOE331bV0+3Hrkirdj3/1ch6752pvlTwJWiE"
	@"kbvqeu1FFHVCs++/89h7buvr9vmsv/TLn71ycRoa/ZGkztQo9bU84AZra7ZOGnmotCWimma/zTr5/gLYS9YBvPT57VvbH+YVdM65"
	@"B91tvkEYRWVy/9aZ+oFjP3AnVtyUdaakKpyjRQ/UVKETA1Vqi1mvm+WeZo3d7vzqXVuVzyv6eXBXFe4+4nI9Zei6uyIaY6xY1zBT"
	@"OipMqTCIY0zeUgCSB733/qO//duhDu9+z/d2et1PfOzjf/unf1pEbA5BS+NUQzMAX3jggc6gf/TWE+W5RyfZLFr0STfIaaM51uw2"
	@"IZLiNNFAo5lVBp9BCSGWiwd2nn5Dd+Mn/8qf/Jm/+v/D4UwXer3lvh8WGGTZUmfx8MrPPf2r//zZX1V1GX2/6F4sr8ZBGLhep8hH"
	@"5Wjh5CoKd6VaByAopKYGqSXsyEa21Hn9n3lPzvzp//hFFWEKn5w3AXyZbMR2ReusFRhM/2cRDvjNL555xx0Hbz108y9//NyTm6Wo"
	@"F4R5Q9egj7vd3x6Ecm8FYNxf+f12gYDmYeJFDIL7GeXre6aNTnTy4ObZ6RcPv+c2f8NwwrHLFYhUhshEwU4+95FxedhXddM4cwq6"
	@"ZMebqsNrOOvXxfdrPN/bJuGrRDGFeOe2qknZDAdVlGx8xnZfgWRd11mW3ffZz/61n/qp/+a/+X/UdfWPfuZnNjc3vfcxSco08YS0"
	@"mGwep3U9KsvprAqhct2umIhVybYYrqFCKWAwFQSLyeqAkEwywqkDQ20SLfcf+fInbnn9kTv/7DsvlOtYkM5Cd7Ay7Cz0/CDzndxI"
	@"A0MI42l1dbRmvp6OdrY3N7LMDVYWs8VBFWIunYg6WLAApUcmTqOg3tatu37yrZe++OTs8VGzkCVgAqgwX9WFvHx+6Gmnevd9wD+0"
	@"Wf2Fn/3U0tA9tRXH4hov6Lk1ajsVet4aaB97eJkTwFeJm9+8ce6cHf9SZpT96fTzPMmqsyfHZ37hgWPvuX31DQdHOqtZCcWJGJMS"
	@"JISiin63E2MdECCq2iiH8bn7wM/X5bTP+dc+8xaNyp1qtDmbHOmsRoGKCUyQGDLY4yBGAP1+f2c0+uv/819vHgPvSapzNGtAfIKg"
	@"cw5A7gpzfhJnplGMSlWqIDZVNsXQ6loDHkrAIrzmMGxf2RpvbMZqGq2muDOVfnwa3YGOHy4eOr7aHXTUSY1gyoozBSxQHbtD7S31"
	@"Y+whLI+3xxtX15Z6vYSMWxMlo6lGqAg70Aw6s6kdGx6998YnH/+SJNU1we5EQJjOA78eaPzFetZaZYYG1290/CC15uctnt0yuCwV"
	@"BY0tKtk2Ll9xjPFKfh5fSMR4aerOr/lOXn1D4K95Wl/0+2M/9F/3MDsigHDONsLZX3pw4dzRpe8+nR0ZxDAN1QQOPoVPWMzg8wyh"
	@"zkWMNJG5yJGIPvfu3CuDMc8Be/v/a4fDu/8q9RbT6fTc9qU7OyfFjGpKJIymkdhLG6UEgJWVFVUtup0QQowxwlKmuc6N0qnGGA8s"
	@"LanXK+WmSJouo9k8SL7AMAgtOQoAZkRgJtlobfvKuUujyXjQ6y0uDPOigLKMNqvqaTXrLRUxs5KVJkHRYE6UgBNBJMAYZuI9Mr9w"
	@"cHG4uqAqZhSRwGgwMXNmWV5Q4Iy5FqZ1KXWxOEzFc0xvrJ0ApDUxUvH1JIAXK07NDSzm6yOpwxIq034Go8DIZKlARWxWHORVCe68"
	@"wDP2SsAe/DfjQ76Mn+p5A8S3dnD/BhqU38udR6BOISVGCBCw/ckLo8fXD3/XLcO7D4WB1lYzxggLSikyFlrBxDlog5aIXAP1pJXg"
	@"6wa8X2mV5joRiD34MFWktPrBzUfffehNGUka4JIxiSVp67QipArw1ltvXVhY2B7tYL5z3N4QzU9JjjiiAF53150TG18YXcmLzAMB"
	@"pBNLZsVMxlekQzBzFIUq9erZi5fOX+z2ejfdcfNgcVh4D5HaA6Azq6p6MpuUk1FVSt7JOp3CGrt3MSEywlRYCE1QMwYRZ6aAmEQT"
	@"A8RL3g355tNXfEd7p46WQqq5zO1Mdxp8BYRp0vS2b3IgeyFHBNDAcWnMTiCmxYXWAwiGZmEQAHfV3H5PVKZXLMD7kr2rr/6DXgQW"
	@"0F4Kxz4w923RA4gD6VtRShXlKO48enn09BVfSX9xkHV6kmcTq1C45cPLVArEmzgIxVqez/Po3O39/gu8o+YtgqozgIxvP/6moXQA"
	@"g/gItlZjgEApokLi4MGDH/zgB5955umsKGC2+1PaoWMS9VSnMcb/+i//+eq4/tIjHykWcjWYMDo2+qcJYlehqohKRK7Z2vlLF86c"
	@"Xz2wevz2E/lSQRdjqCOjiZlVZHBOe91ut5NbCLEO6lThhJpcjkUE4ggnAi+maYYM0ZhcdCjQbuw+/eEvPvGB+y498myx0O8dXTIr"
	@"vXcLbnjmU49wYhBRcQrsyiE0djt8ee4ZzUBRmF6jZdoMe1tqpwosqV0TORpP4P2Q8k08Xkwa6H70/zaBgBTJuAkt+Z0q4iHVZjV6"
	@"cn398XPYrrU2ybRY7i4dXm7gd4i15A4RvS6Iz3UanpsDXkhRk+RhTGV7vHH3wTtv7Bw1M6hTiCSHkGRIACT9tSzL1Ol/+pVfKTod"
	@"M6NZUmaWtvkQQNWFGE6ePvXf/o2//L6nPvLl8TNFJwcZ1SiAqGt86UkVAmLIJdte33r26TMHVg/cdOvpkEez0ilFRdQpqYgUa2bg"
	@"zrssC8Fg6lyWxhYKdckkp9lJExNEwFFc44xohRQbj1x+8v33ORvapJpyevCOo+pCGeLy0aPTtfH2ly5Lpi4qoIZ22P6SE0GfWzQ0"
	@"BmEtzwuJICUJ+VGgyRARSWsKzW22T/L5ph36ovQXbI/9E/rtkQMiUplGTeT3dAc4VTG4c1z/8Nlzv/JgeX7HIWtUwoAoFvT5Abpr"
	@"wJxrj6/rVlRlrbPfePITm6hVM7EoiEkXuJ0kJGBHaHzve9/7rne9azwe+yxrhrnXZB1JJlZ/6k/9Gax0Pn3ui76XxToGJRjAmOrV"
	@"JFkkoBpdFI24fPFKt987eevNpRij5HQupPwkMbIVQHIGLWMdxTr9nrWGby27PSkfVwKSLiKL8CaEMvnQ5/SXvvCkhDyV+D7P1XkY"
	@"QuSWbN3yztf4laxxp0mrcIkTxG88kv5e84YQDIIgTTvS6IXLHORh4ggb07ckAUSU/ej/YpTm36wE8NyNpG/xHCDP6UhfVR3qi7JB"
	@"RkF0sFT7AlBNFn9BQJqLEgldzI6//fWDI4fLOkRJjzIdkdk1pysV/nvfkqpeR/t5gXdU6wFO13GfPv+FT619iSIgJYrBmp2i9mep"
	@"02ih3+v/rb/1txYXFqbjsVefFoogoqJOnct9qMMb7n3Dn/7z/+X7HvyNdZlIpiZak4Z5ZhITEhSKM8nVT8bTspwdu+FkzKQSE0ik"
	@"U8k0OlIo3uAsSjCaUCWKRYFluTMLFKPS1KLGqAEuAHRUNXVQQIOyFqP31VZZXtwk6lCUi685dtN3vr52WtOpuGo2Xjy51L1xCTVE"
	@"d20DpHnUv4abvFwb7wXIGmeI1D2ly/X1Bw1CaNp6n2KPga/AwCioHaLQ2GjJAYiacsELD3Dtw7gPG73wx3zfD+DrOq/qEk0BexdU"
	@"U8P+MkGrUBGV5MR03Q4o8HxLodel/wQMX/NrDvM0du3zz3ttjGhk/ZPCr6aK2YPQRTn2Q3d27jywhe1i6IeHlwKiE1EqZI9VQLsZ"
	@"2toF79bA15nhzG0y07th4xfF3UViCEgnArBWmSFeuXLhrpO3L7tFEKIkLGFBLaJg4iVavOHEDXfcfucH3v+ByWSsmsH7wueZeKiv"
	@"qtmRE0d/8Rd/4ZnFC//yvv8j9LPKISZLksbBGI02DVRNBOK8W9vYiIxHTxyNFph4ogIvWSfveclRxY7L8iwja5FAGMFIS/YmTv3c"
	@"XRIQmG90c7RVWSNE1Dkna/WZ3/0yFnDT999743e/TleywMoJPFRM8qJYf/zK6MtXoRlRJ0LrC8T+Fa3VMCSd7wOqP/SmO65c2RpF"
	@"imrS8WycHnYzC19gxOV1v+/56iulJr6AR2DPtrcA6hr07MXMA99ituT7CeAb64LTLUCTa7/7cnap/IrPzm4m0GuywG56mLPXucuR"
	@"TGukUIfG7rsx2JPGdUTQEBd1ztRO1B6nZlEW9dQPvdbfdnBTp1HrouuXDi0ZTCFUMZnTbHaD/vM+V3u9EPZkhtYvLJnG6G4EYFKI"
	@"pIlFZrw0Xt8Ybd5z/LUDdGgicK1rGE0UohAVuBjja15z57ve+e4nn3ry4oWz1WxW11UVK3XuHe9+x8//u3+zcMehv/2Rn7nsRzHX"
	@"IBGgE3UUnSuasrVCJgUyGY+7g25/OEgSCMEiRTPmuDx75AOfOvfxB9e/fMZXXDx0qHJJO00IOEimPokhk0nKrEm+rZcCGg090mfZ"
	@"dH3n0tNnX//D33PwjpNTrSKigtrIrDLL8urZ7bVPn4VzsHiNn87XimCN/Ur740000v7zt57+sbuW7nv48ohQEbHQfHhBwu7lZTVf"
	@"TEwn2SWbtp4yL2q4/lYdcO6Lwb3gShswMeNu9FK+koW/99R8z2cSJc8D7e6KbybD8lbgYDfHsRFMnkMKIKhwBkerZFFP/fBd7rbV"
	@"y3EsHi5qDBGRqoSICQx0L+yJSmc1WcNLuzjGhqfftAmJkd98Jy0XeZVYW6xtkP/2pfuGX+r/2bt+csUGydkAEqkkqdCE3UB0Vk7f"
	@"9l1v+bUPvu93fudjn/3sfVfX1peXDtx9z+vf9u53nnWbf+u3//FTcS32XUSARacqpLLJW5G0ZkeZJqSFxZVF530IIelROzACDLj/"
	@"Q78z+sJZxHwc1zYeOnvw2bXX/PB3jbNpLcEpHKGRFIlCCpQK2vOdH6qqAHWBm7//Lcunj+xUY/HwKrQkfmdBOEOVL3UhgCWgLvGV"
	@"7IXB6en6WLpnVDAjHnrokf/1/3w7Zjf+D7/61EUjhHHX1kd2neBfvhtd2vZlz8g43bH7y0Cv1ATwqhNgkGs9igBJcpmGV6j4lOwu"
	@"fe6phnbfqfK6Ppt7ZWPaYV3TTMe9JWSSfottnUhR0FDI0Xff4m8brtmWy53QFIzBzCDq9sC/X3vp+vlvEkl0wQQ4qEtQtPMEQx3i"
	@"tLYYAyxadKqugAw6H770qawo/i+3/MgxvyyBtdXOOVW32/cQzvlyOsm8e9e7vu9d7/q++Y/+9OzBf/w7//ujs2dtUepQZaJiknax"
	@"DExiF5Q5EJZaELjME1SVGKMoJDATF0fTydqO6y6iAtFzGa586vGnit5tP/ym9bBjjmRMstWxXY9WiD1PDIKqxBAXDy3LYbcRRvB0"
	@"zoFUCGkRDLSgUfoZCqAyJzDyhVsjCo3wFAECAU8zyJcujS5eufpH7ulPZ8f/x187tyZiAiUtdV5ic9L+y/IYmDZdatvESIsvvqgZ"
	@"4Fv0cC9jAng1TVRaQykmKFoAl4oqJV5KH9avUPzgefH/3e/vNeptf9vz1xumZGuw3kw1knZPcqfdw1IBXGKrSNJ2SdKXceWdNy++"
	@"6dg2tp1XoWVGGJHL4NCK5HO6fHrla26A5yUFPadZgUij7ezgFC5WoRrPJtujyfZktjMdb4+mO+NqZzoZl5NJPZtW4/H21KZPXHjq"
	@"qStPLS4urPSXM1ckun2jUwGDBWcUiKlMY5yGYBKuxo1fPvMb//yLv/hMvCh9VBYcJbPkQwtRTbGeIjGNRfeAxG3paYn2qqJKGaBz"
	@"8ZGnqrV1FjkLMYcsyzfPn+8cGCwcOjCz0JxuaiJ9OoqK8jkVaAOLgaaoGMQJWuG3xvZAQNBnuV2YXfzNxzWk/Nnoer8ABGh+bdB4"
	@"3AgJH8rwttMHb+ms33F0YbPST50bQ5wKTZxIY7ylL9czoILkSpQKGG3ncsl9fj/A788AXqRcJYAm51cVT8YDNx7UzM/GM9Fd5cWX"
	@"ZS7xPF9KCrROoYCKuPkkNU3GZI8As+wOEp47WrC2tJVkXUtxgKTtWjaZQmm2/OZjB95545Ybq0LEGn6oSCVcOLTqi4yMurtm24TK"
	@"a/1+8byJQUTmcsKAKDSWcXNtY/Pq5mw0CWVAbRIhFBF1Ai/ei0/sklBOyzB9cvP8xx77zDPlRd8vht1BVztOBaJURyfiwMzRSXTh"
	@"qqx99OJ9P/fIL//62U9uZ5Mq40QjyNxEoyWyU9Q9A6EUKFsz4/k5Nmt2WhODpih8p+uD1MMbDgxvPNQ7PKxQhen21tb6kVtvirlE"
	@"TTtgsqstKtdrXs7PhiYiE5imMenCzIWSFVJk3fjs+MKHH0cUBzadl76QEcDeS58kP1REo8XXHBq8+bgrRms3nbrhgTM7T+1UXiQm"
	@"9F8ApvfwsjwDTiRzSQpEdL5F8jJq3u1DQN9qB9tZHY1OfQpbh+45Obk63rm81VJxXinDgEZzUWAQEUdQkrA+bQ8kxGbZ3gEO6tVl"
	@"maiIF/EqKlQDgUjWtJoxxFhGVFB1SiWCaYPJ02LvloUD33N6pzOBxQhENYgqnIKMNcvaDTtBlORepPg6B5jnae3NRCTGqGjkIhx0"
	@"tLWzsbZhVcycc+IcVUSaTyYIHo7RRyg1qhPtALRMrsat//Cl93/ywudef8Nddx44fdPgxKpbGbg+gRphZDtXyqtPXH7qoUuPPju+"
	@"NO2Y9h0taqSPMY2O4cSa3Imk+u8IAqbXhb20RKYtuQlUbGM6fO2xW285CBPxHTW17dmVx55+9qGHL5+/sPraG6aRxmYRQdv9g+fW"
	@"/q1IRjMCSbNPNqP81B8JGTOTybhuaKBsMsCeEp8viFlDeESjU8QAPHJpvQoHfF3fnF36v33Hypd/abLB+R4E8fINgYXIDaouTd0t"
	@"bfDNgTnByzqf3k8A32KZQEBGiiJH/55DvSvTpz/2yJwa9PK8oWuhfQKiSOxDUWM0WCuXnkG6ogMvC91ioZ8vaL7gfacQ57Ju4TJv"
	@"gDmodyLwCGLCqJFiRKhq25qNHl/beuiSTSAqQknavjLUQ993x2gYAmtPiZRgQtCBuaqLEseVLsPaKnEOZ+9F+b+S0wtJVU3/KlO/"
	@"dXVzc2MDhkydV5c8WAhYmsEqITBBlMhI0NGcgAgGeHTk3M6l8fnRA5sPuOB9zHMpGEzAUuqAKmqoMspSZhTGSiACy8mgYtqAzCnu"
	@"z2mpcl0sahNR0rkzo1DE0cgqzNRrTUBnKpov6U3fceeR206OUCFG13RtbX5hJCjisGfREntVkpDgRzYzGoiImDQOKTl8dXUCmycA"
	@"NtX5CyjR57dRM/SXmMY8Z6/Oyip0IX6y9u4Tx777hsEvPrMjQjNNnLj4krW61xYNSjNUpkpYIJNnGF8BjmDPfauvzJGnf4WcoFf6"
	@"QJhNV0kvNNOjeXHrkq06OaC4YlB5Gb3ndrPBnDKY3HwzQx/5Uq+z0u8c6hUrfV0odJjFXCX3lpkhEjDjDDQwWtLrDABAU1MxFdWY"
	@"Ad4VYXjk9IHFm1bP/uYjtmHeBMogPPqO0/54b8QdFRcYBciDxpQsDYioxxPEJRNTUUeJKi/w0dxrAuO821nb3lrbdMl00hrbRRNj"
	@"c/JNKWaOyihRnMFgFDhzjbqmKLC9NaLTwcrCZj2a1WtZrhrpvM9cpuJFxGjJ3NIAgUu6ZabNTNEZ5/PeKGkWslfEYs6OBAmXthWg"
	@"IvDqzOhUQVOwduGKVd0D3R46IYZchURs9hxEmwbueTrROSfWNAm9pVOZ1otBRYSoce385d0sK1/vzZTGDzafSEdgEgA6p7QoB3z4"
	@"8Tce+PVndrbNQCdzziVfugQw30ejhhpEHiHAtJmemwib2v+V0ZS/goObfyVE/1cw/N8+BITC4ERVA8Py7YflSCcbYHjj4vaVDSee"
	@"jITwuY/tCwx3speEKWjB5b19rMz5bbuvmEwTU83fWu/1kC3kw6NLCyeX/aGuLHRt4OqcMwRDJGuNJjQL3qDp5tSEWBNOnBojrXJO"
	@"VTKCVrOORk4oNWeLd64Ox8e3fv1ZFRcsFLcN+m88PrNp4+TkVIMhUtUFleSpW81KWtKBA43Q5z7MIK+5DZoHpv2uQqrJbHNjw6sm"
	@"rE2dGsA0fREC4lIjINpmaoNQNJpYRFCGxBJlcBuXx+WMCwcWVZQM6uhFQzSoakN/jSYQ8RbVxDsJwshGnYdiQgeTPXCazAWrhZYm"
	@"RXMPGgaQLWGUgKMKzYTs+GmMaswEQgOctvW8PUey53oNVAFJIZPIMxCl0f0Upxq36u0nLl9fAfMF3ZEqSngmwJAAnKkx2mK/8OJg"
	@"EPUsJ284dvim5fzzG5UK9hi8fSNTgBdaDuy5W+ZC4hBEsntT764fe6t28kc+cN/m56+mLRE0wne2bxa2DwF9feFe2+jL9mEDoAo1"
	@"hEiLAUMc+Y6byyzo0C3fc3T7sxsx1gCcOEANxr3J44UgkbJLrxQk61zsmcWlSW0inzd8HJEkpk6FhIQ8FOgcHQxPLXVOLWSHCwwk"
	@"Op0aok0rmgWK6B4pLhFGJ4QIhbH5iDAYowmQkUhcFyUpGjVRZXYwHd6ysv3Js/VWoMfKa09M+rGqa5/YICoUUW9JxzGCpjItZwJR"
	@"71qvp+fKAbXT1F1oKOlxJgNfc+q2t0dWB5XMVAAXzUSFiEmKTQQmCoXAxBonYQpa1c5MWqUgZU1ytFVVVTVcHGaZF7GQ/jpD6xrm"
	@"kyWJAoAJTWkJ8jIBfVoBEWEiwDQ6x6Qkl4O5o3EQaFOmkoyiqjBRMYgzpxVFTKhGgiqNrXCaIaSbLiL9qBYi222J0v4VZZb4aEIy"
	@"mhQuOucdztfhmRIeZNAI7l0Bo0E8QGWkgGh1sKVZ+CNgFhytAFQwYVQTBU4tdQsJNO9clHr78PDA7cdWvrhxUYShoR85IFxbx8yt"
	@"v3Zd1q4p5dkQXl8AOmV7igOoSpNlSSju/KHX9b53dWqT2/t3/e5Tv20b6iBkNHEQB4b9wPaKTgCvKHc3kWTvSrkWmDKDOXRODpbf"
	@"cPTQ22/q3bMyrXZIO/mDt3cP96984tmthzbD5RIGjxT/CDGAjXH1V8a4FOKImg3sKuDedZaGy9zSGoSm6R2KCsUYTekPd/q3LC/e"
	@"fjg/0mcHQcO4LhnN0quqCOFUBI0xrrVyx41rS0MFa3a8moTDVrkRjYp705WI+U6hvTzuzNDBcHU4ilVkDUEUjSaZqopqYvybOYpN"
	@"SszqotedhvLravdS2HMikRYspHkAjKKEIjLuMf9BuwwG0pBI6kh+kAJBgzsxCCmEF53tTAAcOHagtiot8SauZITEZqgMZRQB2Ux0"
	@"E421MbVvKLD05lJmsD1x9pov0nRXdVdJwNAkKFgrPX1NyYB2wS1hPM/djUgFRe0lOd4IfIrjtVrhOhcfe7zaKqEiBk3NSypBGpwm"
	@"zIXxElEgKcapSDTrwe5YLN5yKL/rluVPXXX/9jNPUaRHvP5wL5cJYAbnxHXEDhQerV5zK6XnkQTdrtnC5V4XaPAapnIE49cPH5G0"
	@"VlQPAtN8NpUyWhc5XMpySa2i2RzcF6l8pXcAr5QrJLKXItFADWZF0T39+lsX336wuPc4D/lptjOKO4wK6HhRlt994+F33BouTUdf"
	@"vLj2qTMXPntWp5rWMNlq6cSvUd7IfO7GRucG14jmzN+SJmcTMERk8Cd7C3cfXb3pcH6gmLnZKIwiaHSEE/UiARJTODfu7tBChJBm"
	@"0YgN7zDNYufm5vMqPU16VQSEOhgi4XKfTTGDIU7rrgxnNq1VAHinIo4QEmrNkmxt9WhnvLTUdSE4dfQOQHqAd4v/tgHSVmKmWUoz"
	@"MwFoWafjsqnF4L23EEXEixqbQJpMRgTC5AHZyE3P14dh6d1Dk74NTJzIcNA3mEl0SELVSTCawgRs0wFkWuhqs7CIgzaSQkoQJk4o"
	@"18b8lFgbWmZ70m3uNAw0XYJwrxIGnzPbl+fSQJuZMEih0Gs7YjDSFFlkNuGZ+59sbjgjn6MCpWlsPs8uNBUYQ06862D2E69bedtN"
	@"vcPdMO0s/+p/PFMDMJ7que88Jiyr5IDmLEe0Qvd4zgNA1OSFCbZUo6Zz3c0H3HVdaMoNfn0A0F6zIBEhiBqPvv+Lt3vfX+w88aEv"
	@"c4MqmqoASpz7K+zngBchAXzrn0de04rOGeikbW5szp4MWS8s2YH8sK+dD5KiU5ZpD7NYXplO18aTnVmCu7HHzpRfNcMZWhG2axcX"
	@"eU3BZI0JIWCB6KF3x9Lqaw5nNy3Goc5Qj1kysqEnQuhgFqzxmBKBuN040KwGxXnnzWadE0lurA2p1zTrTPFLVEScGAxUlDz3mSdP"
	@"Hbl7YXllC1NKrbFykgWvYmLRlAJRE13f2hocXxYHIggV19oufpX7LbE/I9nt9TL12+tbdVU5lyFGEU12j6mBbBN38kGUFB3aCMQM"
	@"apGiGhHLGLt5trq6mvfymkETqz5haw2elGR30OrhpAVdurRx1EafualVAzmTe+jnqSLeG8GTWsN1gP7zKOnOq2WBfsU/FROIS6vY"
	@"qVESiMW+9u2Jnc3PX4AIjPIcGcB2X1eaYTNUJcDijR38yTcd+aOv6Z5w2252JlbF585X9z2xniYubzjev6lb26x03ikJi4xxVtcE"
	@"FCpAhEEQm35A24sxVxJp2qemObgm4D/PhvrX9cA6YvLo1v3/5Lckh21QrSmfpL3X5dUpDPqSBVv/wt/Qt3425DUzM2kRoaoqzz/6"
	@"LB4F3ofeyeHgTUdO/cjtPC6Zl+4le+o3v7D1+fPbX1rDOAKA+LAntn9tOlqCXbi7UDxXm0hyOLt1j5E5hrcdOPTGk/7mXpnPJvXU"
	@"AsV5aKYJ4rfQ2CtJVHNiArMUNhqABO2QQ3edDxuGvohAE27lrmXTGahOJTDCTKJmCpowmz22/cQv3Hfwzbes3LKCQW5aTawMsRRL"
	@"KLlzLhPzO+PJtKzRcwAz7tlf3lP+A8+fdVTVaATzXnc1LzbX16fjsYO4VupepK100ZLkzVKqSviPCpQwizXNRHpLw8WFhU4nD1Zp"
	@"qok1I0SMiEYmQF9FlUqQaiKgJed351LgJJkqXdCkKUY5X8FO0xoKhLQ0k3gBOe96Cuy1wHhrWZzuyZTfjKoa4SSaMwb2s8HDH/k8"
	@"rpiqNpDPtT+0if4NgT+KM4nxO1b9X/n+m9552Do7FxAsUEL3wMeenmwBmUhGvv6GxYFMA6NGVQQwToKdG1ftpL6VYkgNoyn2IplJ"
	@"O5DawkTcI50oLQGA32j8JyGqsDG5k4zfaNJswqhJ0q3aL/9fhATwbXgS5+bl8/1L1pw8sTN5YqeX5Uf/1N2a+asfffjMz9zfFDlO"
	@"iETNeE6Jw6/2Y4TU1rnbmtJsvgmaBGgMit5Ni6tvPtm/49A0n004iYz0LppoIjCSYgbCRKMxQr2hGSDSWim13XckFKjAkneuioha"
	@"UzGJOM657mkqKZoKa4IU+E6WwF2FxmdnF859qXO8v3D7auf2Q90DCx3M6lBFxppVFEjuQlXOtqdL/ZUqlgCs0Rm6xvk9IVTWLPG3"
	@"EbX5IxASEDTThYPLWe4m2+MQTIVKl1r+KOmvtbiCmWgi7iSzL3O573a6neEw63gKSglUiqqRApME1qggUkyNVpe19945RYxgpBc6"
	@"bRaOGzFYRzNHU0U0gwpgMfkEt2aRQIQwqajuGWbOM+vz2KI9N0+IiJklyaV0/RgpIrUG0GdQJUM9G/RWJ1/eeOYjX04TnOb6cQ8c"
	@"L3uVWOmEGu07Dhb/3x89dW9nvdqaUZXinCsu1t1PXtisgI6yZzi+1JO47c0DIqyh7nzlHrmy015KJ1CaSeIRSGhF+zR9QgUFITQO"
	@"mundabqXpNXVjd/Q4wkgORI1GoPRKNKAXGxsQO3VGbhesni7zwL6Wq1P28tKqnWcR7TLX7pwcuteZHLxc89ARJ2n1bRrOgjZ84W9"
	@"gJ/CuUY+E5KTDJIYjcXx7spbTnZee7Aa2HrcbAVenChUzMiadSr2aRZjg9ZUnuKTrblTVW2ULJq5mAcRrQ7BYhKlFzMKXCYZdoko"
	@"rchAmwhBhXP5oANAGdKIFCKzM+PZuTE+c7Y4vLh0fDE/PiyODTh00VuMUWaMV7bzQytBGp1L7r3LjXP4fJ6hdnHe3R0xDTBV9FcW"
	@"e4NhOZmWk2ldhTpWaTBic9CMNEZGiCErsqLTyXpF1ut4l0VYREwzZOccogg010yBGOrJ5s5seywVjx48urp4WKN2fWfsxqMw2RmP"
	@"S1T06r0T550TcwzCyiBKCkQlxpiKz5Q9NTGC9jid7RlZPw8E1OYAfS4q0mwCN3yENLmlwqKwFItgJp3uuPjMv3xfuFQ6yYwBezw7"
	@"995n6daioDa5Z6j/yw8ceWO+FsbjXBjQFZk5J+fWJ4+t76jADDmk75MTsaiQhrKz9Jlnqqe3AloOaPLDaIi4RKYSON/VkA7YabG5"
	@"KTFLoxNCG41u2DfK1ExTqznAlG6laPNpjHBfDm4/AbwoqVhEIQ5IfG5Mn9qIT25qrluPXXUEYm2cC64leS62WvlfO/YTCNwdBAvM"
	@"CU1oBgxw4N4bDr/5FA/qRtwONHUOzEjQCWNEoMFMoE5drqqa5c4Vmcud5pnLMuecqnifpViUNJnT9i1ijHWoQ2Aga1oZZ6OyGlcu"
	@"SXxeo8+jIq3mgPPZoS5cE6SViCZOPc1sE+Xm5qVHN9BDcXDQPd4fnljtHOr7Xne2NbGqRodzIbrdHmuP5cs1Eta0uX14auu1GfxB"
	@"Cz/sLAyWhqEMVVlOZ2WIgWYGU3MiEM195vKiKHodn/laGWOMjKQlWxqnXoN00ZFKN5++cvnMhdGVtdn22EpibeeuH/vD//OP/iWt"
	@"rOuKwLhdjy+X6+e2L5zZOH9x59Jatb2N0RbHzLU7GJZ1GWId6yiqhCV9jcS5MtllAifEPA2md/GirzDh3Av7pIF52442mhA0ycRR"
	@"LUKA4rCsfulnP3L1Y2edc4hxd3/lulQigFiCAVcFf/k9N7x+YWKjbZUcEhzKaIbuwvmtsF6aOsTIGbBTBoAiNSmVds671f/0pWem"
	@"jYhgy5cGnTS7DpVxGbhjWLzhWHbLge6xlXyhn6n6qqpG03BuZ/b0Vv25M/Uj67P1RnPatUKo30hdnIqItKptLX+A+BobAC8cZH8l"
	@"7/HuJ4CXogNIKLklFyQTFY1bYfbQVaceawbRhtKHVlqthbUTFeIFlSGShoiQhkxHcyhuWTj4jlt7pxfHKMt6AoWjBiMZLBICl6l0"
	@"fb+X5/0i7+Uu92lCSxUq5pryJIPU6WsDTEgyxEglMigzrZkjq3bK0eY2LDjxe6i50oT+ZrjHCOpyF4XYNJG4Reho1MYdVxQaJlY+"
	@"PSqfHm26y1hy/kAnP16sHDo4uPPQrJomlf+9SnBfyft9L4imEFozNTDGKmEoHd/t+GLYmzcTc507KExoYMXUOYhCRTVKNBrIrnbr"
	@"i6MnPvGl9WfWWMN558QXdBXl/JcuLNrwQDEsoocXFLAB69VqetN0jOn6bPPCZOPC9toDVx7+rYc/2V3tdToFCq0l1LGmGg3BgqIx"
	@"jBB5HjhQrmkFnhOSmkFmwwkTEeeUsDn7RbNMQtRYdYrOobj84D/75BP/7gEVjxhbV+Hrm9GGPySgKqL9iXsP/8gph40taKYWQIpF"
	@"gUbfuzQtA6CEOWxFPL42iTf0YzkRCnvDjz6189tndjJB2OvvJTB1jHEReMcNg/e+4eBbT/RO+FkedpyUIjWSKrWKuU7pFq7U+eev"
	@"1L/+WPnrj649s1XbNyreRqhATUOzhUlVkeSH/NWfuRce0L+10e/9BPACcwApsVm5VweEzS9eDRZBJLuThtnWsPZ5rRWrAOGr3MIN"
	@"9x6a5oqRZgu68tZTy288FZaxzs2MTsSHGCsGOGSF63eLXqdw/Q66zuUOQhNGi9a2xYSozOmRuxEgzTJMzDkwGiMQ4cTPdkbr567I"
	@"jF3JJUpM9BdByxc1Mqb91zqGzkrXD7MwqegyWEgbqZGWxp4icGkzC96ZcM3C2ijW5ejSzvD0QVXdZSOBkkiWvAYHbzsnnX/ZamE2"
	@"5V4K8kYaY7ux18gDpJeO7VJVI5NMc0zYuZoIzS247sZjF7/865+2ndj1Pc00NiblIV8oHjn3xIPPPvr2m++dVlVW5CKMdS0We/QD"
	@"DI/4pTuWT2cr+Z99/29/7lc/1Dmx1Bn0B6sLg9VhPuxmw07e7/jci9eadZAQSaO1e+KN3RekeT8UbWe1sZ3MSBRJlHsBxbsGGbMk"
	@"3E04NUoMsuwGvDC77+fed/ZXnlT6pIbEvRIITfRPWhaWmFFmfNNi8X+9d9AZXW5m1i5FuQyoA7ETmqreUUrgU09vb957oifbWbfz"
	@"bBz83Cee2CIySdEjAAZxTsRifHPf/+l3HvuB2waH/chNn4yzKpoz8y4lMvgIAatuoTcuLPdvPOQWemem8tTWuW/YvDGxAHjd6A77"
	@"+7/7CeAbu5+e0+4956sYo4nIpS+dT3KVlrpwck+ZtfffxBd0c6sm28SIkJ/q3fBDd9nJ3oRTYXRkiYoixaC7PFjqDLvZIBNPQR0I"
	@"g0SJMIrBNakoTZJBuhQ8G5og0goZVBQSFUYhKU6z2c7sypk1X0rBgqLBQ4xiIk4jLaqJUiKVwiT4s+SLI/1wqUqCBI3yMRugOgBq"
	@"Sas4mBidoKNHvvPOtcl298qVwbGlEE0F0ghKN8yneb/R5ABRoNXI3M1hSMPGtNogu04BraKc7Om/mtgmpEEihSJK74zS872dJ9a+"
	@"/MHP6MQ73zPWIAwOSmfmcm5Xo49/9hPfffrNQWaqGUkvonAUiR51REeyj3z+N37uP/xcZ2kR6za5tDl6bM1A85oPsu7yoH9oub86"
	@"7K90u0v9vFtYpibGGEmz2C4bCoLW0DyzXBAodUyJyghRwCVBCwpElIbWysasgszsZHFk+/NnPv733j97euJUjAEmeyqPhplKQODQ"
	@"uA2TwoHxj9174FQxsZ3SISMRVRxJMSDZpTX3rqcXyOcuTD5zge8+cvgKip/+yMXf2Qy5SAWIRAck0aPM+EOnhj/1nsN3D8fl+Hxt"
	@"0aFS5+kyFXM0Q4YIB3LhwCN18cHPTn79oSe+eGH7aqJd2Tc6BkBsljeaV7D9yL+fAL7pHYGITMeTlABUZb7W9JWL/K8a/AENAGJw"
	@"1rtn+YYffG21yFG9VQMuICuyxYNLxWqv01WvSqAiq0gRn9QIkjhKsmqUZiQn1ozFZM7JvlayVFRdNPg8q7bKK0+dK2Yul4IqdCqg"
	@"gWrWKCCINDPwhHEpa+XiqYPjBzcQbW69t8vDTPrJjQy90Ni/YblzeGGzXLt07vLg8Ko0Sw2xGQZTiWZVbW8fcB1H6LovnneBfO9f"
	@"2Hu5DCpOQRFDX3M3iY995n7Mgs+HVTSTRF+hKkTV5V46/M37Pvrn/sAfX/KFxco5LyJwZpCozgsq1n/nX/zDcV32fS9aFK/OMicS"
	@"Ywhb9dbW2uYzV0WpuXP9Tn9psHBkpbu80Bv2fM/nvRy5d945RS0ljUCMMDNBdCEqoqkG1dpR1GvNSKcKgzkrTUs7oKtvPHj3993y"
	@"lj/zl39y9vTE53moY2LEcA4/ilOGVkaqVsLSbkG0HzyZ/4Hbco6vKDsgIFHT1IcR4jLjglCBAARYpjgf+A9+92r2A6d/7ref/IWH"
	@"1k19pIoEpSmU6jXOfuKW/k/9vptv4JWwtZWJE0ZRT3o1qvioPlgpXb+hq//mgenPf+6ZhzdDCUAQHH6P0v2vKCmB/QTwbTQZxou0"
	@"rGFUJwi0w2+58dRPvP5SsbVdb6pKvztYWF3qLXXybifEOoaaZtEZnTlxjh0wEKGp966FUbWtm5tNfDaoSuvI4iLpM89RuPzEuaLU"
	@"HBlUTUgzYTQ1OHF0zWItoQ0p1UgEonvDgixluFpTZS45PzelasaNSR6nwNJdx8u8ziXbubIz2hgtri7NwizR6bWhasBEk/zmtX2R"
	@"7jnhiTCuLSS3yw7aY8v4lXK2iwZHQbQi0ycefGh89YpkRWg0hbQWOhWv6nweHLJ+fv8TD3zyoc/8+F3fW5ZTpy7RekCJAUWeve/T"
	@"v/Ib93+0s7IAo0OyOwYMXnyTRwDS6srFyrY2NjafWiPMeWT9wg+7vdXFpeWlxeVhvpD5Xma5aK655qYSVMxFVfNOlCJOM+8y1W7M"
	@"iqk/MTxxxw2nb1u88Q1HXvvBX/zlR3/3Me+LWFOoCeFJCj+gJEk7JRQSKSZJnpV3Fe6/fvuJQ1ynpfGUCRXmIAGuFgji1tEl54Gy"
	@"mf1E8fj1p9e/8C/WL86SBUyMKt5ECVNlnP3oif7feM/xo9VZV468y1OnBmRqRlUINFZFf+n+Se///ZELv/L4aAafqScsMl142r5s"
	@"/34CeAVF9q/z7/ye1vY0WXkQQJxWFz/3jB7yp24+2jm6VCwN63414UgQNUKhpqnaURFRRrRKLwKI7r4HtlBo496VmJ/aetYkuFcz"
	@"rXj+8fN5KQ551DQ6E4VZDMFZ5rxVUcRrBHc9D5gWBrCa904Nx1fXpdnxMewRM00MbIhDROfoIDvR35FZBg3RX3zy3IGV1Vp9lNDu"
	@"vaX8lAbpNpc/u44Uz4be0Sz67m0X0IhEyle8IobEP3fEaHt7Wk1Ov+1NthWe+twjHSvMeeTOZ5Ilf0HErNCd6egXPvxLv+9170yG"
	@"yE4kAfDO607Y+bv/+h+UWZlrwRCcilBdcoIhRBwoRpoAZOZcLk6MFiPLaGVdbtSTM1uX9WnJxPnMZ5nvFfkw7w67RbeX9bpZp8hz"
	@"jRpBX1ewGXceP/e6Q6f/yl/8qYEsFFXemSJe2f47f+unzagqSe9svr899yVI6+UkRZXqNIZF2n/1tiNvORDiTu3EA1NTCAqhAs6c"
	@"wIBY3Xhk4ejAPTqmSk4GsqpFzs5UFIQRyZA5inqz+F3L2f/0A0dP8bJVU/UKC8mVwqgikWIhxmzp8Ecu9P76Bx795Hqg5o4aLDJV"
	@"FC/Gsu7+qtc3TFXaTwC/1/P+e+1ACdICTARX7z+PL5x3C+7SoaI4ffDoa08t333o0M3Ltee27NQShEB0UCeAMCT0p12o5bVT61Zj"
	@"zJodK7bgOI0O6ktceOwsR6HQThLVNFIQS6ukowcOHyxH07KaipmoT3/eltgWA0OX/VuXxw+uyyxJCD3P5BwwOizdcTT0SKvVsq7v"
	@"luvjK+curp46vBNC0iFSa/Rj5sIZe8GfRuigkUaw1jZxzw95nq+v+w594n7CzKIpT7z21n5vQSa4dO6CXC37nW7wpLNkKCXiRG14"
	@"YOHTj33u/nMP3XP0rsqso5lQAy1z7t989gNfWH/i0O0nqxjUGGMMs6qaRdYmFKfeOZd0ipzUMKg4iyRNRDPJ0v4yPShRJt7FIqyF"
	@"MTd29Io1Aq3QTAyRdIxZNtPq88+O3BP+h//S4dPHtje2Dx858tN/+29//rOfzzJnoUzjXShgIkx+WKm1ckQUSU7D4sk/cdfSH3qt"
	@"l51LIj1KSKvCUWonFPO0XM1Q2Q3DzjuO9J94fBtCJxqjEvCCQCZmAE2iOiFudPwr7zl2Z2etGk8zn9FMlI2oIAOdVjFyYfXXnnV/"
	@"8ZcfOVNG76UMaYU4gVLzUcX+8fIc+57A3/S0/LUGCs0mESlOnNBbybBezR7fuvo7z5z/ncemT232e4PFg0uiqGaVJvEVMktOv63E"
	@"267brswVgFrQR1rbrCRgYOrhrzx2dnZ1J/MFVaEqArM6oMqWeyunDg+Gw+21TavMJVJ7o68wN6BytZXDwWB8fjOuV9I0MNJKSySN"
	@"Yok0XcmX3nG66tXK4NRTnCNH4+3lAyuulwWG5CGjIk1v0/L+VXX+QfZ8rPRxdb6ccc3nfd7z3/hGtakWpBPN/YxB86zf6125eL5w"
	@"XhyY4CcVpxChL7Kd0XiQD7/7de8SBhUIvYg8O7v4137h71zNxsVC1/e96+f5oFsMO76X+27uch8tmEWAThqMK6FvSaDDmr6mGZg7"
	@"dKIInBVefJY7XxTmvEHNuZj7qDl8r0RYn47OjyeT8o/8xB9e7A4/d9/n//R/+WdiWTmjNq4Arf4QxITq4AnQQz3EvMBF+6O3Lv9P"
	@"37OyWp0XSzbqtbIQkC7AiVCVKhJiZA7X6xe//vBoLJYhKBBEKEahNzgyKkm3aOGn3nnkx292NtnSrFAm5mtaxnWqFkxid/jZzd7/"
	@"8z8++/DMRKW25K6TZtvAriD0/vFNjEJ7O+b9BPCKSwBoWY+NKopSBCqq4mwUtx9dO/vJh8szo6Xh4mB1GFgbzTsfmzIPe6Uj5xJG"
	@"TUsguw2BkaQ4+Mzc1TOXti+sF66gCGieNKtCHvvHlhePr7jClTvT8dqOj43xeOO9yDaW0kDznU6BYvTY1UY9rll4UghdMwxA7/aV"
	@"zt2HZ5xmKqZCwEPKuhrPpiury0GMgFMFmSXYXPZKqLWfbJfWLl/FPv75z3+zaMZk6W5CgThVCKPFpdXlEvXVS1eKzLeCGKqCNNin"
	@"4My5s9/7pnceH6ww1oHRe/ePPvIv3veFD7PvA2qypjAw1mLMnOvmeb8YLA6zwpvVVV3RPJlBHEWNAnUicKDSBDQFaH46Gs62+/UU"
	@"dR0DRB1VyaiIcMhMbW1Snh/74B595LHv+q53RthP/KE/ePbsea95oAUIFY7imxl8GgFItIwiTiIMA/JPvXb1r73n8Ep9UUJUZEAQ"
	@"MTCji0JTSwJRCF5rjRqrYweHV6N89vxMRSCIcNTkrEB1YOQS7b9708H/4g1FPllzyBxNmeYkae7uCKjqxezwX/2VZ35ns3aiTFKD"
	@"zUV0AtXrBHj3j5ccHdpPAK+ES7S7uw5Jes9NRHUqXl2cYeextXOfeQIzHrvllA38DEFbwcjdfaJG8TlR38WSF0czCoYIaMiRj65s"
	@"rZ25VGRdQr2oA2srs6Xuyk2Hs5UisMzEzdZns+1JLl6SvK7OF3hJwIsIpLLYHw5nlzbDetVoJYkkvQBJ+so5Vt90gxzrRgT1mlxc"
	@"BKqi62trKnLgwMEQgzptP8keOmiTyFLyeY6XSJMlXjh0IM2ooRFIa/yrosTVowcmk9HG+kbhOxKRiaSFBgdVkavb6z7Ku9/wtrKa"
	@"FEXv409+6qd/4e+HXjSJBjoTUGgWLYngU5zCoeh1O8OuqcymFQ2Z16Qh1IjjABQaSYWvpu928mePrXxvp35tzuWqGpeTSagJVa9B"
	@"JaePl0f12ixXmU3LD33wg//qX/38E08+4fJeoLWnq1mmSL5xDuIpzqkg0uzWTP7qu07+he9YXigv1xa8ZAJEF8VUEM2HlrYVRYAo"
	@"Ds4ZfFnfdfPByci+dGU2hSbRDKFLxuu35/rX33Xkj72+15lueNSKKJabegjTfWeiFTwHS//0M9v//OFtaPJE8wbXSNJBAVFYs7ew"
	@"f+xDQN+uh84zQJKEa6TEmiV7mhnEOXU2CZtfurT27KWTt57uLg0mNhOX1rQEz1cCqzQzTWnweGYur7Znl585n0cVaKZeLNRWDo4s"
	@"LZ06ZF0JCJnAkZuXR5zRUwGhShTulSlWhUAiqd7nmo8fv+rMzZk4AqEoaVjWlTefYl9KBnNCNSFiEIvmoVvrG/1Bf7C8WDPCabvj"
	@"ujcnXstcRTPt3gMQ7doWfIUxQDsDViTPF2mcw6SpVmmEHTx8YHtnNFkf91xHotFLoIlBBdrzj5958tZbbn/9kbsfWH/0v/35v/ns"
	@"5IJ2pLbKjAoXLUmRihd1UIXASYBF1WLQ6fSLup7V5Sxzoo0bJhvzThEV5yNOWvUjhxe+y5dv6Po3ryze3S9OcLZQTW1SlnWNUsYX"
	@"JjaOAnGio+3t9e2topMzViKmQgGdKlrNCRHRRoTUjhDvvaX/P/zAiR+9WYvxBcSZqnemlDoqwUIBIMjBHoY5d0oBBLXCRHONMsDs"
	@"zbev3rzUwWTmJugYlhBf09OfuG3pL737xA/ewGy6pkLVZHIplEiJhJkgwnxRPDAa/I0PPXuOaq0PQtOjNnYLtOQor/s9wO8J3tlP"
	@"AK/2BNDAoI2RBhqdzjnkzkSWEAfR2ZmdCw8+c+KmY/mRhXGcqkqSqk9qnXPvkrmT5HwJ2IlqkAtPnOGoLiRPGskVyoVjq8Pjq5UP"
	@"EdGpOlGWcXRxG0HBJAJqdAEZopmYQiQgOoqHVgzd5cW4OSsvjUQ05TFtljPpj/cX33C00hpOg8BooFkyzgWEsjXaHi4vdAf9ECtp"
	@"1haagbU0aw3X3tzK3USQPldLFvrqCaCx0yTURLTZJGvYVzTL9PCRw5ONncnWyItGi6ZO4QDTbhYKfPnpR69i+x+972fvv/zlfLFb"
	@"T+uUUmNoXYEhKqrqkl9b41TF6DMZrgwjbTaZOnUtp7XVGYfCZ5t1GWaTuxYGh8fby/XsNqdvXszffHB411LvDm/Hy8pfnem2SUUz"
	@"RsCAGKIZmX4lgYi2jFZiBbxrAT94eukvfM/JP/H63u1+3SbrSbTTGYGIJGdKr4pKK715RYZ5uDRq0roaRUU9Wfbj9j1He+++9cC7"
	@"b119z22rP/a6hZ9848qPns5vcls6XdfUJUFgIs4kvZdEG6bEYvj3P7P9q2en81V52bMlqZjb6Aiu2+XdP15UkPmFQNCvrI+0T+p6"
	@"viskCeZVpcXgb8zf9Bd/yG7vj/04E6cmYhJV0zNWi3k2gIC2li8dl198/Pzm2atd6VoUkxBzWzl5IF/t1qhBiqqJehVsVxsPX4zB"
	@"mzgXSVa6oAsHFi48e6mIXUUWXJUFZvS1B50fXJUz/8fneTmIqAEOIsJgsXfX0qEfuXOUTWkMIiqisYYgUtNWUo26d2jh9nvvNK1r"
	@"q5JFSfL7E9sd7XIubLnbiKRbReeeN1/rntE2XzRWgpoYjaSIBIGDdqd48r5HLj5+roOuy3Jxqplmhc+7eV2X43JS5Fk3c5PteHLp"
	@"hu3x+sjtCDwbCShFi/HsfaLUItU5ySZr26NLmwW9igYmRpAw9TLAwZ3NP7rc/VOHhwe2153UXqI4MM88dYzemeCf2XFXtvDMZvnE"
	@"xvjcxmxtZGVka16gmZeel8WOHFv0Nxxaec2Sv/tAOL7gBnESR5tqgOTJ8h4IdBEmYgrvyjiNB1zvNUdRsfzCeT8WVaU2vMxkqBnN"
	@"VL2m9oa0EGIMgDk397FMLvUCeroaEsRc1O7D9dIf/cVnvzgOmuyTv2k7uq+iiPHS68rt+kh/hbP0iqOB7kf/5wGIEEVICYDCmDmp"
	@"n60+/48+8ra/9MPuRHfmShOIdxLTuDMh9vQERSNIMPfFeGOyfnGt64oYLToy4+Ebj3aWexMpQXENOE0HX9XBojn1aYEgmBXdTrHQ"
	@"cx1n4+jofBSK1k4E0LrW1f7B7zp16X2PS0VRFyEQKmK9VubTvNvVqt6BMERx9GCQBraGQiXY5WfPHTp2yGdZ3SioKmgGk7m2HuZm"
	@"6NeVPLxOO/orP3LANcPGxvU5fTOLEi1Wub/1bffkw+HT9z/ajez4jgipYhFO/XBhSJN6s/yD9/74n/uxP/2zH/rZ/+03/3V3mDVj"
	@"i7YNue7epQrBaLG3vKDiti6t5wKFRtPkXimSG+v1xYWf29yYkX/+0NLx6SVFKezIBETZ1/JWcbctZu6gh0rN3igubk9jjAypAxFx"
	@"PusV+cBJT2LOIHGKEML2FBKdiohLKslUULW1qpEooe7E7vFF5AHipJ9xVAsUlrzik5oynShI1hUbkpSICucuxtfIzpnAIoTimHc+"
	@"82R5ZhTgBUb9JgP9L3oO+CYllZc+uPE5auT7ENCrMQHsEUkG1JCplpdn09H26bfcOXYVxZAcBISU5BVuzpRgVKrPpMS5R89klTh1"
	@"FWt0cPCmw53lXik1MwXEq6o4Ec2cK7dGs42pkyx5hgepB0cWJXfeufHWOBenphBHpyqisBDL7urQytns3CTBK87owXpcT3cm/cVB"
	@"1vEOzmd9c4WqQD3plGq0zrBHsZ3JeLCyBO8tRIDOC4TaEEY4n27j2l/tOra+gF6Yewij2IWM2LovqAs0qBw+dnTxwNLV9StlOXO5"
	@"816DMPqoVdQr1Z9490/+lT/8391UHNIO3n/fb5bazNg1nYnnNNQNKCeMZNHviNfZeOqoUBHnFE5FRcSAMus8fnWnqsJtq8O+1SIq"
	@"8FSjmotRI1nVUpYMlWdYcPGAr1fzcDCzgz6sumqBs6KeuDBmnCBOidI1Av7JcJRQgxiEAiemVJu5WXHjgj/cMZkJNO4EbFZOHBoS"
	@"QvLIlHneTezVxs04wZXNJZn/J0KMLgvQ4Ic/+8WtT6+VFE2eEa/8Se/vHU9/Nb6ZV00C+Ops1m9dAChtMHGO5qs6IkEosnN2s3t8"
	@"cenOI7MwE/VIgsyJ6KJJmwBQzSVbf/pSdWVSSKeyYF0cPX3UDfMKNbwaoZJ+jEAkE925slnt1A4eQLBaezo4NKycFXlRTaZWBi+F"
	@"ABCjS0Wg1RKHRw/ONkfhylQUSYdAiOrKZOvx89OnN6sz27ZWd8boVsjMZzHvWiYK7fms48tZOdncWRgMXZbBjLAmMIvtGXFftxYg"
	@"rdOlvAAwkyp47sZA80Kqjc6RSmlVd3lx9cSRcTXd3txQi1lH4bW+Uv7J7/nJv/zev1iETOp6uNj5yGc+enG0lnUyla9ITiWVpMHo"
	@"WNG6nY5Xnc1KFTWjAAxRYQ6UgOh7D21tb5f1LQePLITgWdIFVVKSipGDeDoH1iLRkj4rAyzAolgETIUqNAeKirXkV2fR0dQ02VuS"
	@"5jHTyt+wkJ1cpE5ETODjhHFt6sU38yOCz0mru7lXri8rKc0agomDc1dj5x9+Zu3ZGfU5g/xXcoR55cAPL1mgezUlgG/XCUCraYxm"
	@"NkxIclSSgK3Nq8e+8zZ0NcSYmI6yC3uIiWQum10drT91qWN5IGNHjp4+li1mFSv1KVSoJlggiftH2bi4EWbRwYGoUfdWB53lXpCg"
	@"ot28M9oc5cyjUDTCDHCERCFyv3zkwOTyetyomQkbH3uVEmGjri/MZk9t7jxyaeuRi9tPXhg9sV4+s1Ve2Vo8sai9TFRDWY12drJu"
	@"p5N30qh4j3OMzN0TrxOM2xPHdwPS9WFLGntGPM9fk7nnmwKGSIfKanhdObiysLRYxrKsZ24bf/ztf+Sv/qG/mMcMpkIbFMUXnnrg"
	@"s+ce7PQ7AkKUuzaee40UNFnDmFiidXW7PQHKydQ7DzNvJoghmpgHMOkWj+2Mt0bh1pXlRYxEao2geDiBREFU0CEoDVBN01OZW7aB"
	@"iEQUqNArATGAyQpBxCkymASppnmVn1rKTy1HTFUNEYIsTixuzDI4gZO9hjK7bCyqtNOBdGlatVHMyV8QIzTPn5r6f/q58ZZRyFfm"
	@"rHE/3H2NBPCyl9t7lzz3J8O7Z6VRt0wFl4atsndsuHD7sSqWSQy/XQlLzDzxUS49dkZnVNVS4+HTx4qVXs1SVTUtATf4RasbGt3W"
	@"5Q2p6emIWPs4OLCgPWcMEHSKDo31pJKMEcGbSHRBNDq1GIt+tnxsZefihm0GUQWFIo24gogCGsES3CHXq3B5XK2PV95wRFc6o1A7"
	@"52IIO+Nx7rNet2iCWvowoqBeW1lfa5vVghDPTQAi84XhNnY9hzaqBm0wD2Myk42RZG95ePiG4+KyN9/0xr/5h/77ZXZQBVGJIpnr"
	@"nZ9e/vBDH8+KvJ0tSMJz9oB34ihJ7EYBZ1RRA7udHusYysqLd6wCGJFFccbaq8w6+QNra2XH3XJiKZ+MOxTVnCImQZPggwEqBgtW"
	@"t8simVAFjgoDHBLyE1NCV3plpnQ1GFwdl9A5veyPLERXiVIsiUUXs7WZbJS5ZLunjonjk/auk1if7NGVbcWaAANBMRCqaqbd7u9e"
	@"Dv/uy+NZsyOegKP95/eVeLhXcKiTb9/C/3mGAApRaTzTAQAGp47BprPx0bfdUfnSCSAS2z37AOQuX3/28vTyZuGyqVUHTh0aHF4s"
	@"rUzPsBMncCJO5jWcKgJ2Lm+yZiZijFbI8NCSabREXBHpdXvTybQKpULUxFHplKpOUVupi9nS4YOTc5txp4Z4AZt01YRsBTIooJnC"
	@"/IFi+W2nph0LIhrpVADZ3tyKIQ77A6eJkOgatVMm+ei9PIpdE4FdLYo9rdPeRuqa9NDqUDdGPGl2osnQBgkNE++iMAgXFhayondx"
	@"60qeucMLS4XLKgjERe9+7QsfKaVOAwYVfT78jkzmkI1HApJrcKcoqkmFQEqMaRxu0XtnEqc2Gr7+5uHb79nydrjE4qzyjNoaOgAU"
	@"M2YiJ1etnzFDVKstMkaLQWJMQkBRQxRGWCBJBLEqC1xWf3JQ3LCgQ2eo6ejMEAXwQB4ujv1W7cTvniUm24WovoUIVXclp/bY9LRw"
	@"UVp0s9Bd+NVH6g+dnUZtO4n9BLCfAL6xBLBf+LeLMo27yRxv9q3RbLU9XX7dif7JbhVLUZdEFgHxmoXR7OKT5zLJZgyDY0srNxys"
	@"pUoScokWKKKU5NZnFIo4lrZzaVNNHSQwSC/rrwwl1cfiAky8zzvZaGvkTIVORI0GFQjEyawq837v4LHDk6vbYWsqSiHcriuhQhWJ"
	@"rmRWHO6sfOdJy4lIVYpQTLxz453RaDJZGC7mWRHNQtI5bir9OcySegM2TNE9Q4Kvgjlcpx6RQKDkdymgazTpRJ2zJGsgFlCNWD62"
	@"/sx95x/80vqTW5j0O92D2ZIv8vc/+JFLW5ed1zkV6NrRgiQIXNuLF0moMJqKONWqrCC5gxmqKKEOtazkt7/rnpvfftd6N26I27o8"
	@"O7llB4EoAeIhLp2HmiF0rbjpsD/U8au5HshtUWwg6EnoCjvC3LEQ6/kw8Lacy+GiONnLj/d1QekCm13cFtLRDDMJz25ktUt+bdKe"
	@"IdJEYYzJz5GJINQkVIIGacfCjd6sEXGcL/37B8Pvrk1aC2fsR/9v8QTw7Tiefcnq/zmJvSHCpy8UcA4QdVbF4mB24A1HJ1oCmUIU"
	@"RtUceunJs2FckZot9ldvOhyymhq9eNIl5rqImpBigpiMoWwaRpc3HZxEGmK+2OssdEXo0whCXQS7/cIxK7drDy+OlEiLFJUoSs5Q"
	@"cegXTx+qprP68lQp0DRjUMJljMJG9GjlLTcsf+cNW7PNzGUJJ5AooKi4EOLOaOQy3+l0oHO4p0EedjcEZBeCbkpRPk8H0MBbnFsI"
	@"XltWCOYbtCIq4pqQRUrizHt1XT/L6yenFz5/9v77L9z/5PRiWJIvnfnCU2eeFlWLJlTnNAFOaVUaKgaqqE/rWkKKOnFJhcJ18hgC"
	@"J1Vd1xWr/NDg+BtvufN77u3fcnCss1ms8mz4oZ9/aO2h7XtvOZiHiU/C4RJFnMBX41moZ9mBvhTUvvjF3C913erAH+i7wz13sOMP"
	@"9LODg/xQLz/g/SKkIBmZsnRS4VQ22xaax4sjOz/2Wszh/eY0qqoIGAEYqJ1urEOD/zf3p8xHBQqIqiCuZyv/7kvjh7dn7eRln2v4"
	@"LZ0Avnmhfz+pXGPufU1pK00QFSFNMz3ytpvLPAkMkDDn8mpzeuXsJRWVrj9683Hf95G1U4WJqrYE9uaJb59VX4/rnStbzlQQg4b+"
	@"gQXfz9MGMA0QhTLGutfrW1nPJhN1YkTyFxOKh4rqTKuyx6VTh1zHTde2WAMqQucARbSEsiiPfd9ty+84NSrHdRlVfSMVlmKwaIxx"
	@"Z2dnVpadTuG9M85tYNg6ScZdKb1WAamN8S1pag9RfS9OxOsd2Zv+gXtaDGijrpwQLFNjBnSxZtsPrj/5uXMPSI+dlb4UWVCrWVah"
	@"okQiMkYhG+47iUgDE6spWjCGAKNa8BazuHzrkRvefMtNb7195bYjVYfTOAsMA+3vfP7qY//uiw9fDKGO954+1A9jqAVl2mf26upJ"
	@"ZdPaL/XgiRgJg9bQKJnARWagi4aKqIGY1KmJJCROSdZvNIHnhOOn14pSHXybTxWUqGJiNavKx7LL4saDLu/Y1k7SmVJx0LRwkpKA"
	@"MNHBXPZMvfjPv7B2cRabEcF+ZfgKPl6ERbBvqiXbt8b49xuHs2z+n+vaaAPM2ss3Pr8VNupsWASb0QNUD3f18qZFIMPRk4eKQVbH"
	@"4NXTUvkWW9JKTGMAWMO6D9Fo4iAmAidFN6PAFNFEqWJIEp6llQtHF4JVs+2Zl9wiPEQFaYnXOx8ZJlkcvPVI51h/7dPPVk+MIcFD"
	@"Q2IKkujZ8qmlEtWB44cm/enWlfU0BiCISIF6FZpMN0cXprPhwmCwvOC8CxYNpi42GA5SOS+tZ41gj6xAklxOMWiuOZ+8J2Wvf2RT"
	@"7ycGFUhLxpaNyTBdY1xj8KnYdV77GHMqKv1Tq4OTqyGEajSbTaZxVoVZXY5n9ayu6zqEmoQpRRVOnfeaZXmRFXlRdIpioZv3O8Vi"
	@"xzRMY7kTtkTyPDon0tlyX/6Fz8sIwfl//MUdOPfff9exhfICE9UGUYiuZdWVaalW3LSKHGDdjLlDBBTSWsSJAyGadEZqUOikTaEO"
	@"5uJ4VgZFFrNQQiDRCKWKOWFuru+K1UU52He5jw9eBZPMtcCawTrnKuFKmELz8+vx2a1yzlFKrN5vTxDolY9jvzibwN+kT/i8L/tq"
	@"nA18k95tcyIcqo3p+Op2cfPBuoIY4Nxse7y1tUnFyuEDC8sLs1BJlry+dyenAKTF57WZ77GVlxej+SIvOkXpIJYG0EJpKmcT1B7L"
	@"Jw5vnFubbowLcYygClRMjaCPTkVLq/0Nw+Orr5t86fKV+8+Eq7UQqgqLerBTHF8axxoIw9Ve0cHauSt1RVVNu6MiCppTH6pw5eKV"
	@"re2dxaWFxZUlUW+MbGrq5HkLnwQnxdBEp7bkZ+LmsFFGBRrhzr0tpthzFyaf95LNuUdmybUG07oUCIRuobOw3NeEqgWEuq7rOlaV"
	@"xWBmKk68yzq5z7zPPMBgMcAiwqyeOsnF9ag1VELNw27xsQ9+evO+K6JOo0zE/b3Pb8bg/9r33tibng+xVC3UgjIW3ofzs1l5uXPn"
	@"CgoH80QUJc3YzrbTL4hBTMQA32jhJT8WCW4xO3D3oTAjarAqLUTE6JzzuXf9TPs+2RnYdFaOJ7m41oDIoK3ARktVqDW3ov/E+s4O"
	@"4YSkxDlA9205CHjlh6l9R7BX9w2WkCFWmFwZ9fWYAWoQlY0ra2VdLq4urxw5UMVafNIeaAETNNSMVA2TMhfJSViICYwsilwzD1ap"
	@"lU9j43YuIQaJigMnD6/LpdHVrdzlCjFlVHOmkqKw11ldhkJ79x4+eePS5gNndx7dsO0SwMotJ+RgR7gDIKLuLPaOZscun18bbW8X"
	@"rjBAzFSUZiqu8C7OwtXzl0ebO6uHD/SGA6pFMxOIgyQRs1ZAtRGja3CzZIq8d2mgMbhPkqK7WtN7H9XdWTso9rylXSp8lbSYhLdR"
	@"xZDIkwQkV8l9t+eETb6hgCoUqzEzi43TGZMnehD43BzqeCBfHH/ymaf/7RcSnb+CeZiq/m8PXJ0F/A/fu7JangeNia5UW6Y+bpTj"
	@"hze7Nx7UoSKmQD836eTuDq5LzsFIdjTz88Mc7ECHTuCFOWzu/hYpDJwpnWqnXNuwSfSat/JH14JngEkG2Mj1P3f2fA1kSIW/tvrP"
	@"+8e36Axg/3j5BgSOyZOXyG8eHLz31CiMvfq6rC8/cyHrZCduvkG90CUNl9SyN5V8QyptHtGm/Pfeh2mYXB171RqhM+x2FnsBsUkY"
	@"CWBJHCNIY+kuGCwOIjiajL0kLo8DGrNXkgkBqDSEPhZuOrBwwyEduHo6OfjuGwZvOF5VE1Ex9cGY+bzf74nTclbC4LwDwGhOVAgH"
	@"VWgIYbIzrspKRfO88JlvmLEp36hApfUkRNogkLYCldZO8vpVgDZx7IGr5xESXwXdFAjMWglWqKpLlP+Er1mM0YzNCNoApPW4pA4h"
	@"kvQwVBWITiLBpXwZX97+5N99fzgfVAGDIVIYFVHlS5cnV9bCPacPLHJbzMxnqblxmttUqs2Ro2m/C28mQUBtvVfoIE4BFbrUr0Cv"
	@"EdMmDDAmSisjGCEVJIiYQAUdjDF98mqnzpw5adam5+LOiWIrUbz38aly8A9/Z+tiHZFcBq4ZGe8f+wngWjBnf8z7ezuBKoQXGtA5"
	@"Uhx96+kdTDPNtq9ubK9tnLz5ZG9pGGFQkGx4n3uEomXO/2/xIO+9zeJobaQqVQzd5W4x6FiDsiAFdBAqSqMHRCXCasb+wsA5P5tO"
	@"QPiYkVBAopFiztM5USPLiZQ2zAbHF7unh4fffBOXHBEFTqiANzPS+v3+YDAMMVRVLbte9KksF1XnnKvKcjQaTSYTMRQ+y9QxKSFw"
	@"vhWbcK0GLhQItHEhZKNhs6ssTewNZc052dMxfNVr0OimiYoY04SWCknEJVOXNCiaTk1hSA4OCqgGtmBKBDn0w/DIzqd++gPl42PJ"
	@"BKFhLyWHIIFC5KH12bm16u7bDq2oRaGqiWQUr2BWx8naTpiVrpO7Ik+f1BTiYUn+DQprXBF2p+BtT6eANlI/6e2yme+ykKqonljX"
	@"9VBITkML/e/ZBAAARND3e7/2NH/+oY2oau1Jbib++0ng2yQB7Mf0lzIFKOgEEeisdo6+/fQomyn1wtNnFhYWDp04WjHMU+283E2d"
	@"AJsyOHmvpz82VQ3TsHN1KxNXs+4tD/NBYTQ0LUQTiVxC31UgYiSFZux2u91BfzybVbPKUzI6pcKpOaVEJ/CkCkqHaZzJanH4tuNB"
	@"Q6KQOHOaBhBCAt5n/cEw7+RlWdahVlVo8kpMCs5QiBhiHSbbo9HmdjUpSao675wmpnrrgsZGPSntOqQsJjLvaBoilF0LZuyxo/la"
	@"CaDlFSnSfnLa1GgpWyaNPH4jeq/NqU/Nk2MQMFrwrlhyqzufOPeZn35/9eREnGdUaRKZA9Jf9kZv3h7YqB+9Mnrda1cOenGhoncU"
	@"wKIzenFxJ1SbE6V33b50iiAxIib3lSbnKSBGtDJTrRRII9HfZPjG1cfgFJ3qyTWe2+miiz38KjYcURESyRAOuJwf+Lsfu3T/dpTm"
	@"IzZucrYf/fc7gP3jm3CoonH0y4bFkXfeHBY42Z7sbGyeuvEUMrXrVHgTK4+NcoKw4VUmvbE0HKinYXR1S8lawvDgkus4Y1RpVO9T"
	@"qHMUQGJDzxcHiCHGKJkrhl1xrGclDaoOpIMJIkmlQ1DvMih7RxeXj63UVsdmw5U+Rf/kNwYYWXSKwcJA1ZXVNFpM2w8tcJUkiUUA"
	@"RpbTyWhnNBmNy/HMAZnLcp97540JyU4lfSLnt3XpnKMu10HZu//bSh3wq+QAZePoJtgVS2MLlClMSRFL79iluEj6qKSVsCzKSrbY"
	@"3cmf+IUvfPkffYyXQqZK846iiGz8HFLXQpE8WGAX7jtv3Lmhc9S7FYkSZmpw0YNOyQyZL33YmNY7pfoiKzrOta2fzo3Yk3c8jNJw"
	@"ONvJiCmdEyPMOar3saie3aye2eoiT8hewsb28qygniKRQG/5l8/4n/nM5ZkIQUXyQCOxr+KynwD2j29G+BenoAkIZsP86PfcbEty"
	@"9cLVldWV/tKwCjVkr3ra9dXtLn0eoiJJANjKOLqyowByt3R4BY7GoKmCbUx6UxXbijGz8QsHENVM2Ovl2bBbC0NVJyNwRyphqnQ+"
	@"h9LZ4ZuPaddbs5IgrQ9m2uuVJhwl9bRBvz/sB1hZlRA4dWzXodt3AFWnkBhYTsudrZ3R9qiaVSC885nPnbikUmCNuFDjXPbV+OnS"
	@"rgQk8OYrmc4TSiivQUJaxktrEJA6JxWKa1g5EVLTa9HtrgxDd+sTZ+7/B7958QOPy5QqEkVFVcCYdP9AJTwAp8Eqt+BPv/e1w3ed"
	@"eKzDR1y9XOiRmvmEQqUmKEpV1KtzsxjXduK4Ui3UFfAujR0EDqKNL9pcJqmZljcVgtArcp1o9fRaOLPdRZb804BdxbuUiiEu7TmE"
	@"rPu0Hvybv/bMl8dBXeorncIa5GcfFHilHvssoFdzAkjotRCEBQMRqqqb5YuryzUNIhZb5k8DTTTBqI3+7SCh2dghCOecOkWIRV5k"
	@"mS9ROnUNo7Il2tdpjSzSNdMBmIpowpEZlb7vVvpL1Uo93RhXWzPW8JlPkHgdY9HLFxb6MzWKZqZKVio1WuvYhEMoCFJprF3uDh4/"
	@"vLy8vLW2OR1Pmqp473QgpTDAOedUYx12NnZGWzs+91mWd7rdvOcl93mWqXcQmJnRmsqUe/bDhF8XpElB3MMRIplctBL5RiBKl0bP"
	@"SXWNhMJl6ouu40Y5+ehTD374S+v3ncMUTjWqUdLwoA5CzP3TRQAXYtBj/uQfupu3Lp2LOz539/lhmPr1Rf0e2z4ymQGePoPVKjVV"
	@"xcSbDxdn1dWpWyz0QE+XchkW8Gi8eJnUY5n4oNLs8nrQcWK8PIrntzELXd9rUuDumDztIDZKpEmlCt3+z//O1U9fmWYqwZI8ajNh"
	@"SFd0/2ndTwD7x9eP8TdA8x7dX1HAC0jWBjg4MEbQ6mA1p3XoLPcl9yrM4WVmAnjx4ryp1Ah1rKIFgamlqo4CAz2hIFVMHehpZXQK"
	@"E4o4YWy95Rt5hIR3a+vlmuy+TVq+jaiZUaJbyJYGq/VSNVrfGe+MLVomGmgrB49r7sFK2s3dRoBGKdaqx8wFaQTBokTzHX/o2OHJ"
	@"eLK5sVFOKzNzyUuFbTJLtFYzD00ylKxsMhnvbO6YY0ddN8+zQadTdH2no3lGJ3Q01jRRSqN2l+YhScOtnRZQtPk+iGYJoNEisr1+"
	@"ti2EjibkCdRBxURolquDOd1h/cjGmc89deH+p+pHdlBCRVXELEJgZBIQhSjUwegAI2qEzq1LJ957d7xR18NGLqJw0Q8fGAxnunFR"
	@"4/d33OlRyGIQDzMnjKICaiYdBqvXynJ9nA9yrgz9Qke7DlkmHnBz2W1FiKwiR3XY2i7Xp7oTe+bF5QgIUIrAQalzE2RaWrKIYG3D"
	@"Qx94Ov6Lz14s5/QqWlNjEM+bVl+0GqgxzPNAcERyfQZjIj9JQ3DaP/YTwKs4B4gmjFXbtZIkreDEIufoM8lyFvv5whKdbrmdq6Od"
	@"s2vTy9vVqFS4rFMUS93BscXFY0tueTDCtLSaalFSoZpcbQ2EOlUvBjjvmsmvCcQJIGYGg9BBjYl52TDKk5xaO0tlQySxWNHcwC91"
	@"l4tRt5zMyvEUMQxXF01FoniQksikaLQplA261O7izqkmtcUolg87h/qHJzvjrY2dUJYWTaG6V3GAcNqcKaE2/CNCy1hOpzujiaeD"
	@"yzTPxYv3KArnO0WW5z7PNPdpITo1I2knOOU1M4pKItdLS5sykJa0t5FsybwqnIIUyRiNIUoVC4pTN56Od2bV7Kntsz/zKT4dAah3"
	@"yMDIYDbnY8ZGTsglMn4kZUUPve3G5bfdUi3ZuJ4UWYEYjJIZTd3jw4Vtz3O685/58MZp1S+nHqZQ0gIkTeFz53KtsB3L8WTmJuIs"
	@"OsDD9zLJBQBjtDLYLOQzSI2uy5zPaAApjA6OqaIXUxANpEfRYLEMw0O/tdb5Hz/8xLlIiuyZOkXMt6xfglkYRZkYb3Nq6j72tJ8A"
	@"XuVHIi4qmbTlIURhC8eXt89soAKcWSLOEFaG7tiFJ8LTH7t/8+G17We2q6tThGtfblEWTiwtvvHEyXfcvXTzwR3ZZLMfJkQwBBPJ"
	@"JMskm3Hm8kxUwaiqTZHtVMkIa6OzSTNLbnMAUzFpTKtKIhQGCwCyYVEMumHWd06KQaeOtaqS1sIwDXNTRVtiEq9XbBM1GC2S7A4H"
	@"vV5/NpmOtsbTybiKQaCJzjKnOqVXUMAoSqGqZY6M9bhUVmE8oxJ1nNHgFZ3c57nvFr6Tu8Jr7r336pJpQpo9J7FtJwJ1SkJVLBoh"
	@"acosJCJDCKGuY1UjcrHXP5D3T/ZWTi6sFsPBv/7Qr+yMNrq9xePff9elX3+sPjexOqYiVpyDJTpphCRH5IgM7kC2evfRxe84zpO9"
	@"bUxiiN75GJWaCSpYpSKIuNpd+rDvnN3Y/JGob/XuWF12pwGInK+rpXTtNRc1MxeaW8Y2Z9Rmu0MBEQcovBMoLQ0xDGbNYrUoJMBq"
	@"SA4UorAYZOHQJ7eX/l//6YmHxiYi9tJ73gIUAYNQQrJfa3a1kcb/+8cLwRj2j1fw9RGR5AQCssOTv++OA/fccPFzT1340GOYAQ4a"
	@"hSAdDtx+dPvqRnVpNo+Y7Ra+Js4mzYgAwK0Wp/6z15/8sTvjQRmVI6iCwSRCXRE65x5+ZnR148CNx/pHF2srnZBUqsIIRGMSt0z8"
	@"ocaZpt2nZVJxiDSSbeRQISwpUAZbXFzsLvQafywzBxEgWIO5KJkQpOc9FWyhdmEDr6hINZvtbG+X47KuA0iXsA8qIBYMokIRU1MJ"
	@"rLp1uPvGWzCtLly9enG0PS1LMYp34pxkSap6V8ZZBM5pyBROnbg0NnXOqUqS/YwhMlShDjFGhogQey4/2F+4ceXwLYdPnDx0eKnb"
	@"W4y5i8Jh50MPffZf3/eR6PMs5H4jTr58ZfbwxmhzVG+NMUvlMiBAgWylv3BsMbtzeeU1x3kgm8q4DjMIjQJ6R+dJkWguChPwlhPi"
	@"WR4ebbx1Uv9AJa8bTVfKaWZlQ8RnK42RSB8WgbQL1v7Quci/o4mQqpKBEFIsEEYnUDWKg4iFCKlZyOLSb5zFX/3As1/YiZmgenmo"
	@"/uk2p4gjLUlWY99Aaj8BfOtcHpFGFodceufxA99zeoejbtYvf/fixQ885gIoLhrhiEjAOzEH1uKoEUYxJLevNK9tZp0WKejevXzP"
	@"f/H2/O6VjXpbvScMKgXy84+e3b589fDpE92Dg2C1gICLifNHo9BibGSp2YI/sRFbo0UljLQU8xOAJAKRGIIABw4ecpkPZs2OrokC"
	@"gWDimFg73SWve4pb6VOqqrBF2y2t0gqN5XQ2nUxm01msIgwiqlRYmsGqgZ2yeu8b3/q2216rk3JSVZemk6tb2+vrG5en25uT0bSc"
	@"VYzTUE9DVcdYxWBgsiIwQ+pqvKpzzjuXOeezrFt0erkfdrrLRffQYOnw0sqBweLSYNgvuoX6UJUxVFmQSkTyfNZ1f+/XfuHxqxeM"
	@"Tsx5eq3NZsG2K04qViEapfDFSi9f7bthwcJmqEuawDyh4gwWzFSYmRNK9OYspklrMKo4x9gr65vKydvL8j1lvH1nq6imRgXzjE4Z"
	@"ITESBNQa0lCTttvOiRKhiICIIyFm8w0RQJ04gjHW0im2iuV/+dnp3//Y+bMRFI2N5MPLAbhro2205MUsbpsSCoZvV/2h/QTwLXQ4"
	@"CESjI4L52/snfv/rtztTqCHKUjbc+u2za7/xlJiXJP0oLkESjgxItbW1W157/FtTX+HUgulB//o/+/bFd9x4lSMqYLGv+eVnLm5c"
	@"WDt2y6litVvHMo06jSJmAphZtNjwOloPSka2SsJU0syYlACYZGUokGjW6/cGywuRJqSKJJwIJKXlgl7X4O9JAHt1e5ig+T1bWkIR"
	@"USdiMU7G08nOpJpVdR0QIYAT9XV45013/LF731ltbvpIzbJYZHAZxFWCMtYhxjKGWTUbzabTshxPp1Vd0RBCFUMAxHvXyYtOnneK"
	@"otftdopOr+gUeZZDCnHegDrSLJJmJk2uNRNEcUrvh72PP/XQv/rYB+tcy2CTuqRat+jkPit85lTTjlsNM5iBMPOmImKq4hQCRkuL"
	@"wUpxpiJmEpyJUCjKSEcED2V5qK7vmJZvGVdvLMuby2q5rLNQM0SoMrE/wUaqZ54GGnWQpjmwNLylyXxVOv3LTm+ns/qZ9eyff+yp"
	@"X35ssgMnKmKR4sj40sfbZqddxSz+52+99elzFz56ZqyqxijcTwD7M4BX+wwg7SoR6Muxt5+uFqLFqFR1ssGtle86Fadx8xPPppUo"
	@"a/Z+E/LvNDFW5qo37fJ+kiWQYN5puBK+8L/+9t3qBu84vs6dXEVV8zyXzEumuwbzmJOQmuA7Z7uIiBlbWAYCGJSJMGRMogdJwN+r"
	@"73W6xtZRyuYyzI3yDrFnotD6TLX/q3twirSpmpg27V9WBIvBmHnfWxz0hv1Yx+l4NpvO6rJmrAfq7z11WqeVqgZnQGAdpKpgUNGu"
	@"wKmqy3VQYLCEpKeZgH6hsWlMXDJ6bxT0jMGsjBaNZJSkoAcInEvbEqYwE8mMYKzHkzedvOUTq0cf3DjvCj/sDBRpWQozDQSNQUwF"
	@"4ui8+mY0A4jAaKSozHe3hMrd/TA6MSUMUitr0F0thh8v+g/7yX07k7udv7uPW8lDVeyMp1JOyUBCxBlU1AMwUIQiRlDmPythfTSo"
	@"E+e16Oz4hYfW9T9+euPf37/2VG1UFSgZCQrDy1XAKiSaDRS/7zVLn5fZR8+MvFiVsC9wPwXsJ4BX8WEiomS0lTcdW7hx+ZJtqFMf"
	@"NemejbOtQ+++od7ZHn9hU5yjWVr2jALQBLGJkYQADqKQSE0KvRSLBHxhW+GL//C33rD8AwfuXp7EmVGYqXS85K5mWmFNryIQFYsS"
	@"yWgiqpoWyIRKo8DSLCIRJpVmDUmphXQ6/U6e5WWMKo2XDdphL1uy03XyUHtUPNv1qrbnSL9ds2UqENUAo5mKaq6DrL+wNBRIHaqb"
	@"s8U7jt3kNmZkFhGd0CeBHTYLEEJjrFrbmWYEHaVZnxJtyeztBlo6A4kOm8y/GlW4JpOx1UJjCts09lF89x33PPLRs2HgclcgwMQg"
	@"RkSATjwazpWmzbmgQhUhlWwdh8UZpOHwSyr/ASoCYUEjFZkpgtSqV7q9jxb+d8fla6zX/8zZG85v/8ANB25c6C33rQOnEVLVqGdA"
	@"FImigSQNKkqSopoXkvVC3t1mcXUmj5zZ+uDDVz/05OjpmQHw6owNF9le1kgrKjTevti59wj8ll8VbBtbcYu4H0P2E8CruwegwR3O"
	@"D77p5g1XwjkX6UGFBOcrVOP+5OQP3vX05udnz4xF1RoPE0BCvLaTCI2qGLV51eQwXtM7uxwe+scff9tf/VE52qsk+EHXbRZwOhdS"
	@"VtEYEY0xRlZB4eZcSIoRVNIIxuTeu+vKSDBYEppg3uuawLUxO4EPbBmcc5HqvR3AHOVtzDBF2KyBoU0iKYInq8xGyDqJ3wWLCYbx"
	@"6gDcdPDEyYWjubNxVY6m2+V0pw4lvTgRlWuUkSzxSlK+UYUlkTTZVZHTOWguaWc5Ta015cpmXaLZm3NNg0OBhen0nmM33nboxAOT"
	@"K8HTkts7xYunMs0aoIhCZXSEpeGNijVmxU07aIoI+pgwQhMGEwsOgPqYRUpQiDAiVpli+dCjZ/XBT1yxy9U/u2/nNavFaw4t3nE0"
	@"v3kRJxf8gW7e8zETJgYVo6uISmRmuhnk3Bofumz3X9j+wtkrz27W60AAnAqolZnAsRnaaDvFfunDf7IcwNtvyI/5UTxe3D7sfGp7"
	@"lmi6+8X/fgJ4lY9oCApX7znJpXyGkhBVGkxMDZmKry2US7zh99/zxP/+mXi5SupwEAMSBqp7LXJtXqcJQBWY0jSaaTZ5cPuRf3/f"
	@"3X/uHRf9qOj3i97IEo2ytXyiUQnvvBa5iwpAc+cy55xGxnJWltNpDFFUEhU70UITVagOsTvsu8KTdFAYGlClpWwqmlXkVp0I10Z/"
	@"NGQ/QavovAvvNlAIoZAEvkMFmt45ATMyD3K8WM4mgjpb7PSH2TD0pqPZ9vZsmyHGRiA1QT0NJ7V5ZYKIAhNJwv0t47V1IjOFqKo5"
	@"Te+O0ob+9M+Qs5HOFGOsquGw8313vempj72vyoIggELRmPaegUSdTSt5kQ4wJT0bSwNSoS4InYlrPaLVAEhUDaKOQorSxGpTU6cZ"
	@"/ULdefq37rerlTq5Gvmxy+VvXb7c+RIWFIuFO7jglvs6yPJe5jNVY5zWYXtWXx1hbRI3y3ozYpYydJLta/W9VcEYCABO7GVU/acx"
	@"doDvPN3N6+1D/eE9N2a/88BMSFPZdyJ4ZSWAV6OZ10sCY6ZIP4c0KTAlKJ4M+fHO4l3HdzBVMTEBnClNkqajCLQKM3d0cPyH7nz2"
	@"F78go8Y0V4AkUNyiEk2MdYgCBoItaVsAozlxZz748ME337T4vTdNudNbyCOjRjgVEi7zfSn8Rjl9cmP96Suji5s2qQBm/c7w4NLC"
	@"seX+oX6+0Kk7nVpDyVkJy+AdHSwajLBevzBENGLIrTwkMZcYhTTadM+RXpjfLSnYtUKb6XdjJkojkaztoUng09hgSoAQPfqD3SWh"
	@"iFMG8czE6dKws9hfmpWzcT2aVWWsg4JBrKlqUzhvISBrQaG0Y4y5hjYs+Q4n+eemkyGR9FMJIyTCSyY+G6wsDjq996wc/sSDD35u"
	@"+6x0nMEEFESIGpi0kEzTHq21iQaNIp205Kim/UFsbNE0gX1NSwCoITOtwR46lz/2+NZnzglVzKJrMtiYGBnPT+ND01RAz+a7U7zu"
	@"5tQEejGxULV1KbVdFkBS8PjmRVoF0iok51WRNobNoIqY3dzDG451XNgZdPLvOL3wz764Q4daSIeG1ko0b1Sec1vtJ4CXEM7YP+tf"
	@"IQe0lWVr1AQFAsgMB++9gStZbRPH6CgUF6Gm0VmtdISa2Gi2vXTb6pHvu/3irz6itQkYuWcrp3lKdS+YPv9uYumoSBzj0V+67+1v"
	@"PB2GLu8UZTkT0Qi/3F32V8K53374/Mcfnz6xyRH3tvuXARTQZS1uWF6+8dDS7QdXb1qolrJxrCpUBkiwot/Li25jMyW4RhtmDuBA"
	@"8PzCO/xKxQSjCTGbTQf9fmUxIFkKI4mKJt4KQYID31vuLDR/llbU4CwiY+GLvNMfkHU9K8fTybiezKykGWhUaFKpaGaiTavRKmgL"
	@"BJ7NGnKSWiboRAgxIwKdSJb3Br1+L+/7TlfFS1mv+OK773nrF3/zPwR1MGtAJDYvogYRB0UrsyGtGOnczB7cc5sEYTN8IAlEBaEi"
	@"mVkULzapLz74pJTwkgGhliiNAlATCVXlusdT9hKuyLmUc7o54+5V2x1UfZPx/0YoHPMNbEnifmQ0i9YBvu/WwdFFY6hyN733ePee"
	@"Lr4wTSLmrW6dpTV1ImGf2NWs+DYPPftqoK+EDkBkt/5PqjgNIOJPdg5+962TPEBrsShOLRW1pDd4eFMfxZygrsPC4QNWVdNntpzA"
	@"VK9B0NvFeEvSX0ohHITJE1jMQOelvDjuHOz0bj00mo0YYyZ+QRc3PvrMQ3//ty69/6n6wgy1aiqDRUW8igdEonJk4dxk58GrVz93"
	@"ZvvxS1kpg96w6HYEtBgHB1ecy5TzxbS9pYDs7Q6/1mlKawxNH6mqTmVzc2tzY6M3GLgst8acRa0RcRYTiWY3+NV3nnhtv9YUR0hS"
	@"EpJBA6NTEd/JOt3OsNMddIpe7vIMmcLDOUlbb0aaSRo5GGmWiLUwgSmiwkSonl7gvPhO3h10FpYHq0vDlYXeQiEFI5IaUqQtHlz+"
	@"4jOPXq62vSjaJTjs0W4VXD8Pn9OiUsrc41iw62GQvknxUV10ArPMu5WDhzYeuYgxKR4Sr6vV56iWXVOdyXNLNdlzvNSPR0NDc43Z"
	@"GswYc/Kmnv7ArQv/1Xef/D/dO1zNRl4shrjYz950x9ETS52iitWkrkLjc03JUrr6/7P35/GWXNV5MPystXfVGe889dyt1jwLgQQI"
	@"bDAYgw3GBl4ciOMhzu8NifmSOPm9dmInX/x+mRw7iTM4/nD8e21sfw4e4xgxyYARo5DQLDSr1fN8b9/5TFV7r/X9savqnjvqqtXd"
	@"6lafgl/r9ulzz9m1q2qNz3qejAw9+6ieA+gdF0GlPzAxEmAy3D6RAQjDd+2iK/s6mkbkmeA0o+4HqwWRWlVSiFfnySfqxrdvaUzP"
	@"dibbxBl7+5JfKXxNbjcMCLkDAIGV1en81PTwLTs6th3bcv989cAffPvQ7z2WnkyI2LBltQpW8mHCQPPuKRFx4BhOpXOiPfPYyemn"
	@"jmGqXYqi6sRAZawmkoJUGN0wnpdlUzKMUMbqn3FRAOir902fOTN5YrJiS5VyNQiRe4IIKCBSO/6q0tidE1dHqVJsxBJHRmPSCMQE"
	@"w/BKTuABgYGNKapFlXq53lfpr1eqlbhcjivlqBKZ2FJkyFqyEUeRiWOOYxOXbbVaqtbKtVq51lftH6gPD/YP9VX765W+ClehVp2y"
	@"kIHNnY/U+2rzSfOhA8+WyiWRICmcqcbkWg2Zm1zhA4ogfUmOa0W0TCBVo2oAQ5RQUp4YKJeqc0+dYIn0lZVqXrUSLmVxjIGUSScq"
	@"5k07Kj9x+9g/ePvgT985+MYt7WHMGnHgmI2xvrm91nnjtvIPXDn81isG9w4NxpDEaceJKJSk2N3zPbZ2PjzlOf/MngO4SLKAoMon"
	@"+WU2CjFb4/G3XN2sJICzqiAIB+pMCjTzGTZEvedQzvFaMsM7JuaOntQ5x5zZi+WUOpoRVeYKJpqVRglkiTidadu+aOLmXeV5fva3"
	@"vjH1V4cjZ4lVSAFRyibKMrLMjFJY8pYkNPDlkPEzycKz0zNHT+551y3RQOwkIbKqS+SZRBwy+U3e9xnNMhfyBplxFJXBgcFkvjV5"
	@"7LRLXa1SM2wMmYhNRCYCSTu5dnjnLbuvcuqanM7K4ky6MOMXZtJGG6mLNIqjOI7JsKiqD+QKxgsRKKJSFJVLUbVaqlfjeqVc76sO"
	@"9lUH+ioD9epgX3Wwr9rXV+2rleuVUq1cqsa2ZCkiNSqAIxZWYg5iZqEfQwoFq/YNDj647+kznSairKsQHH9B0r/Bkx+chGCZXFmh"
	@"Y8+qhlQMUiIiSrU1vmW0c2q+eWyejOkqIF1CjwcBrMyifs9g+WPff83H3zr+ozeVd1Za6MxIZ5EJZIwjAlKSjrSg7aRqWnvH49df"
	@"M3Ht7m1UHXjmxJmGE6LAsnchJmAvCQfQQwGd/ZXYTCi0AtW+fnyTBcYScOUQVQxev52GrPomMylnE6EkefqvAHmIELMBiQoZaqJD"
	@"E/3bfuiWI3/yqM5l4WCOrfRmCRlXlJJdeLwCNU/wQSfvfWHH7m3Pf/Xxma8fNyYSyQiQlQB4kOQ4z2U08aHhTAoW8iA2ZXXJ6PZt"
	@"AxMTU+kkERsl9tBMsXHtWHK911W7/dZSbTgDohK27topcnR6atp30vHx0SRNG+1W4lJh8d5/x9aSp9Cem2+4dlvTVJwTUZGYbGRL"
	@"lUp5a9/wtQNbrqpvnaj3mxTaEUsc2sDw2XersskQTppF6RoaxkUpZinCZtiAKw0EHUKUq+0SAdL2u/pH37r35v/5+NdQttZrkIu3"
	@"VEj0rHu3aK5iUFh/hS4Trgy5kQBMxMb59mzUGLpr98yTk+j4S5GanwKyWD0Ix+dan7jnu18ciO+6qu/NV4/dNFHfWmlCOupbllRT"
	@"hbPGlNNq/VA7evSZ9refffrhE+0XF9JZRxTGlbmQQr30Wp7n/DN7VBAXhQNYgrbnYS2P2N0//obWKLx2FEqGxBoCxcIsmjKpCqvz"
	@"4gTWsFVSkJA1zmOYB+bv23/qC/spYSbjM+VzH+jcpPvKa3cKkqUWqoIYcCBiFSLNYPaaE+JT938CCz+ZcIKGiMR4eEDU6h2/+O7y"
	@"u/fOyLQljR2xcsq6nqEvakErqECzrS6ky3Kmz6WUBmCK1MmhfftbC4uVKCYmjmxcK1M5qtSrURTHYdC1xA5ChiX0QbwEQSub+r7U"
	@"jHD1hi1779x9w7X1rXFD4SAm5FmiWeOzmD3OHBDnW5e/YdnYmpAPVEhBOdLnkBryQqXo8ZnD/+zTvz0dpREUgGNYhTBlyu3o6jav"
	@"vuuUl17OgVQ5qEpInRF1YCUDoBbVBk5Hj/+ne+SMC7Pal1aLLNyXefUwlPHFAKPA9eP2rVcMvv/W6u3jHW4tkqc2al8/br60v/ON"
	@"F2dfmPGLgAsem0lF0D1XqL054V4J6CLIxZbl9oG2k3Tg1rH6rVvb3CGGGBJiITDBCBSSaILACVCoKSKkB0oKnyT1Lf1ps9051mCC"
	@"QcAydg0B8PLvJoC0aIpZsHUkHIZMyWQAlQxgnz2IoUcBEJtAxIh8hFYiz6NRNBrV7hzZ9cM3N+PUsQCBQYGRfeza2lsr3Oqy9gBh"
	@"VQN56XVVtXHUN9A/NDo0tmV8eGJ0aHykPthXrdeiOIqYLROXrEKNoQBnZCgzDFFMFEc2KdEkt5+bP/n0sf1tl27buqUSxeK8yQUK"
	@"8ip9aKMoZ2w/vJSPFMX5QIRBqhlVDQWhYAIokwxjTWV4aPD5qeMHJ4/bciRQ4sCIlCnR0JrFn6WeSdYCAeX7me8VGaj4yHM1Kteo"
	@"1t+q4lBy7N7n2i/MsNpLEIkXGrZa9L3ZqiEQ0IA50DBfP7aQtvw7bxy07SbDHur0ffzPj/z5odaxDloWSmQCeSA0zIdwdhv3UEBr"
	@"lYB6RKoXPBejTGpDA4ycQR5lVK/f0jGJSspsLBnRQCwmCvURbdu7e2bqTGNqvoSIVEU9gdVLcBLCbo7SLd93fWeqnby4YKEQg1xZ"
	@"LNz2ORlDMC5CBFEQsap4iLMMJXiBqjKJaC54HooYphCUFO8BRQSqcXVkoDreH22vmS1VX5fxW3YlwyRJO2JLSkqRC6WsTJ535c22"
	@"lgYAhSHbFePBS+F//goziU9NzLZcTtM0TO2KC+JarFDPJOJDLVnFZwpnRFD1ICF26o1ljnjaJZ8++J1908c/cus7rq4Oo5Hqkv4w"
	@"5VDW3G0WPokQIJNK3QpY4S/ZL5uMwCiIxHONou+/4Q3f2fdEK0A3idRkk3tCKLKede40zSjagt57AGdl3gZVqfKUSxvJwtET6fNz"
	@"My9OykyY384nqC+xQzjnmxCQeBYoqRr4iFkRf+vg4guz47fGFeHqk0ewr4HIklcWYVEV9qFnwoBk6c+6m3Cpzyq93PXbsy5uvLql"
	@"ldfQkSM/83RfVePtddpaTSUxCkAooMEZANou7d86Wts+bPpLLhFZcGw0UlGIowynnhqvop1h2vGeGw7+4XdkNpuyQk7a3wWA4/D5"
	@"BnDBIBJZUe9UocwqubFGAZugrno3w47Yvh0Dpd1D0da6Dka+RMScSCoVG4/2J6QoGVYXCzyrY4a+dP5U3AOrDf0ahjCM3aoPwori"
	@"hIlDR9WyCXhNNeQAAUymk0zI2RqUADVOoMYYJ2UvwpwO2ieaJ+a//Zm/fee7ryttoWaaDcIGGWbNxxmCGFimpxxq8ejSiCSAC0q+"
	@"IDVGGU8QhLTTTm+e2L13dMuji8dspaReFDB5XKo53cU6594ltbs0Pk2ibigaXHjoyIm/eFI9acPDAwSyRlV0DVTAJRBrBYXJsOkm"
	@"sGqAFepYHBwpH23isf2NW26OGzBfPTA1GybgxZOCCd4rmJXZSfGBvgcB7ZWALqL7m5f+ohph9Ht22T19qaSGrOdsPgikIl5ju+Wa"
	@"Pd64qMSWTWtmsUzGK4uoZAV7EWOMtc4ntfF+kDRemM34CArCHeouPOnyAsZSYlyMChdFf8qrTqgivm5w5K27x+7aU795jLeWk6q0"
	@"TNLRRFQTSYa3j/VvGUjhmGBBBBaGMoxk9fMAY5IstV/uEruGGDbGiWa91bw7rFoATPOiPFPRICXKWXwoN/0U5HJYCBlNBeAZUJjY"
	@"zLnW0dnTN+28ul8jdQGsCSajRAbEGgJ5KgrJBRI//MDLF51LOmcaLSDyTgZr/ccXZ5888iJFhrwLrG+UfVQYf+L8CgR4UGbnQWqE"
	@"lYhMruUJ4z2Ibf0oHf6jR/1UiiTEDWFgWbvbTZfwo7IEY8qbQmxUpSz23TePnm7Kr987d7ztihZKPnPeNTzXM/w9B3DxlTmzuFwB"
	@"Mx5t+b5rO3HHQUDsFapiBMrwKrWh/v4dY6Kpki9XKs25Bd9OBAxRVmISYiJmJjZEbU0GxofbR2fSyY6lnGhtmRnQNR+zbpucT2At"
	@"DaeWdlW3/+DNA3fuMdsrSdktUqcNR54iZQOjolTi7dfsojIpeVLi0IQgyrQlsTSABObVxn11IQgbY6gyzvoVvQHq9igEsK6dSbAI"
	@"KJTgIeESMKmIjc3xUydf3PfijVdcPWBi77yHgLOJjZwkaaNrWsC1ltme4HWIoMwMU6vc98xjbeMZIix534NzrFRh/Sl3MkUDk4QZ"
	@"RIYNoB4aiR1slw7/xWPt5+fIco6eoTVV2S/8SNd5SqAZalUXW/L9t2w5MJX8Pw+dTkHKq29t7Vn/NesPvePVN/85gRgBqO8ZM30V"
	@"L2oNK4S1kL+Ckg4MD7LJIPQcGztYbZILyq0EkHDoz1pRJXainZiH33IV6oSsZ7hEEPcyI6/AdqN2MN76nuvoqup8NN+Uea8JmMCW"
	@"TMRqGcZp2j82VOqrJC4lv0TKHmTJcinJLBzejAXSjGOa1q54ZhmFrlEk7/IfxTtXfzKyUdz8/wQlFdI0TdOk88XnHv7Nv/qTVqyc"
	@"Ee0ABE+SsvgV87MrN21jHKdYgnd+5/D4FWPbfDsN/jFIK/NyR7Zi4QRWGCFiVSvMnhWsggGpTH/pucajp2FJvWTe7LVdUFVPKiA6"
	@"0krvP67fOtyZF5iAFKIexLGXAawKJC/CZSEwVwaMYBkTd+1NxiJRL0aBjMeKggpLRKO7tkocQAxKYBKePn0mggmCLWrJGwbUauCa"
	@"pw58eayfZ9vNo4vZFBUBy2tAm10nAYq+XaPVN26Zp0WiVDnEzgZkQPBQBy+R7Lx2j5aNhyMNtW9WIhbSIqzN41msM/FUWPy1MTAv"
	@"VRdaHepuYKk5R+pkxHQmMAZpIn5mdtaWy0eOHuu3lVt2XEUdR8YEqI4nFfKZ9s1LNTPWWBWIlESlUi6f7sw/cuBZW458EDajFSCg"
	@"5elYjvsCqVWNVWE0AUbjkcY3D5347PPku7sQK7/1Yn4czmJJDBhAiFNQO3XPHJ85viiAyTC69IoWQ5eBC+llABdTHqDKIyXeUk6k"
	@"jVymRDNiYfXe2TiyZQuGD+O7qe8rlarVMnzCGYMQ52T7YkXj1BlpN2Vu8PZtZthC1Ciis+PIzdwG2s0WOcSwkTccIi1IrEosErmE"
	@"WvWx/spAzWlalC008DOADAfZ9awGQquKE8VTR0uF+7N5DrtHCopIf825MyISIkEul2Y4TD9YG7c7qQezUkv9Vx99YCFpM1sVZYEV"
	@"ij0ioY13cuP8QAmkZFN53Z5rRyp1J5rBRZU2czUCvldM4rWzpTScPnzqyKefRMJhKo8QSLaxgad/baAtFHBgGPP1F6aeONlhGNHQ"
	@"RNLenFPPAZyzAOR8hQNK2WUgAKhtH9A+o/noKFQ0TCERiRdbijU2DkF3hVNSX7Wl0X7HKhGpZVVVJ+rhSb2KwEN96pp+OC7vGARg"
	@"AsnQWZyLZiCgzuR8enyhRNVUGBJALrBerahRT+T6JgaFhVRUVSwrkzqV1LNCSZVUIBoEFCUIeAddsQzNEnCfRYy/puFez+KvJlDr"
	@"/oTVKUVuQUhzVWUCqYc1dnGhMXPkdHXWj7nSHduu+rHve2+JbIdJjSUwgw3YiqG17pA117zaFXmIIfLtZO/o1mvGdvrUG7ai6rH0"
	@"+yv6H0Gqi1UZokYcaxs0GI0s3n9k/6e+g4XgvbR7GRtXoi4uU/7ylyTIq4zqHVHKBXupkEpW9nzNVxFewXEZUUG85O2Vka1f6AdD"
	@"KNeVogj1XUM+BlIHBHgHaWihkoUmcSmGZXFCRF7AgFP0D/S3zKT3zmqpxBFA3lBbOuwkcP2zUMwlUymFL3OFaNfLOtFQtmdCR2cf"
	@"OTK+c9hby/AMVmMVTFDxUu3v6xseSFwn9EoD8FC990lKJkNF5pIFAVQEEWFmCiIBRCvK/Wvrwr/MJ3Y1q1r3h5MiiLhDyXghQIgU"
	@"fOXw9h+79q5rxnZs7R8Z0jI1VYwRzrgwhHJM63LE6orJhtVVrK7FKCCqUkP5tt3X3n/8eZKgb0zqtfueBCAixpiQJ0qYTnbOUjTq"
	@"++e+dujoZ5+iRSoRpTnd8dob9RpsBwQ1BpdlVdlJesnhuHphbUjPAVykof0mo8gCJkOrHqHzeu09GOq5z9TG++YlIVJiDajOcJez"
	@"wgjKpRICLVs+LqoqlXKpXCp1FpMImHn6aJ+UbKCZRQAAnoFJREFU7WhfX7VsSpFqYsjHzrSPzTUOTBFREMwlOVs/Jwqiheemyy+c"
	@"qt44nHjHImIpNayins349q2IjPg0UEOwcobIRCaWVYDWQ7Auol0kl5mGQWH1Vlj/FTbxJX35eoHbGh+eS9KECppXxOXK9rj/+29+"
	@"49ACXMs7ddYYSyRSsObDh/mKDW+S9Wjdwod4FVWYtrtl11X9D1YWXUoGKlrMl1GXTAItaeYYSf2g7SvP8okvPHXmm4cCz5NXTwzV"
	@"y6ruocVIbyAzkbCvuZBcz9Zf7g5g81lbF73MBX2EVBVsIJ4GI+2LGClZEu9FLZFhFYVCtGxLZRshKL8rsTIMpepLZdM/MXRy4XQl"
	@"rs4cbp68/zDVOe4r275YI7CKttA63ZAFbwJ9pyeCvNyHo2v4FZrQzP37d+4Y0D6rSCEqpE5SWy/1jQ85eGWSwFYjUFEyhiILBclS"
	@"Ti4qBDLEXvySRWba4PErwufVPmDNkstLawwE30NBfouU4EOwLRAnL5w68u1nn3j3jtvEJRpbZ2DT1MJIUImXDNSva63wJe89ghKR"
	@"CAwZSmRrbXCi2j+7eNJY60S0W6gld1FhXURUUtOHvuS52X2feaL9/AKxYUBFHQeKusuq9J2JWwNhmH0p6tferNdmEqjLIfZfkz1m"
	@"XW9BpEa1ohdyleE6lMcGtGJD0Z8JDFIh9ahQKU55+rljRsgYAy8Z6EfUEglp/9YxO1RL46jaN0hCWEDnWLPx7Gzzu7OLT843XpzX"
	@"BRAZn9HHbAIOvRJ3uMLMRe5w+8yDB2qmIkrsxaonTcfGh03ZBNleH5RORElUWWEZAGtgPOaczUaVICJTk1OGDZbwmmsvaE1o0CY3"
	@"eKM7hMHBvqpPSYThk6TZbCywu/uZB05xJ4pLsRP2YVzba25oWNdY6Yr61fo5QWCFgAKa+sG4und0m0sd/FIfH8gm74JcsIhGaitc"
	@"5un05Gefev5/3BesP+BVfcbypgGXlNN80NkAvi6q53dz1zpQVHFW0aNMe7TXBL4oHMCrCKhaI5DMeq68FNNyMU1EzBFUx96y9fv/"
	@"0weGb9kKgEzG1U8Em4m2BHBdQKAxXiHemAAiFgegXKuYyHqIqoeoFVguV2koOiSTf/Fs+5uTJV9KnUCtgEQBqIVRAcpmcLwm2k5b"
	@"HQWAKCIyZIksMXFmRDSLD0mUeUOjuDRcawFbqKATCdiDPIRg5h881XniTJWrAvWSomTqY0MCgaoBhcFfIfKBh4tZyHgoQYM+cXhO"
	@"PfkoiuYnZzpznYhjJReARQISNp44MCiAZEkSdi04f/c9tvp+04xrg1fZZVVoakgMZ1ILKg7oNBPfTDmyL8yeePDQM1yLCWAwCXvm"
	@"lMmzKImnUHgICrVmzafLrNY4DorBUFYfZg6casWbWyf2MrOzJBlNhWUwea+SCKccRQN2YGC63PnS8cO/9Z2pew6ioUSsIqrIoAJA"
	@"aCEvzTxdDsNPYT4FQX26+5R7kvAXhwO4iKpplLE6srJRQzBQzqd/yLAJIV3/rqGR27cN7h4FYIgJFkpAhEDnlZE3CIKI1CuctCGC"
	@"wqoQ0Dq9ELdNLR6ytq9iB8tS4UONM/c8c+DPH2o9MxdpyXjrRUiXZGhVhBRO0qHRQZA0GosGTER+WcldVUHKwVxZBS2Tx17ricrl"
	@"1z0FEGrGd8xQC43UG4Baevze53C8HXPFqdaG+7hinTgKubhol3BiMMK5sCuyud2g61uytl6qHHvxUAzDbJGrfpNKwLaGPG4FYnQZ"
	@"I3Se561wA1033kpDGDQewxSYVbIKS4YE7Alek1ZinMClnv1jh55dRAprvfMgk6kCayBjXWNJ3Xd7N6fFqj0m0bBsYVZ17qpt2/tK"
	@"FYgoiUhKLmWCMXHNDg53BmvPu7nPPP/C//jW8T97xh9KSAlKOQnra9e2bw4D1jP0F3sP4GLqqChlzIK5SHrOxOPEk1EAk8dOzy0u"
	@"njpxEoB4qIJMpEY1UdZM1SqIG+rmCiob2X/JmldM2th35sjnvtt/zRhFPD/dmDt0Jjk0iwVYhgtFTmYiBMZ4gSiRemIiiHIp6h/s"
	@"PzI7GxEU3luS4CqQjZU6AGCB8CbWbELITUH+a+WTpkQCD0t+2h3/8rO7Pvi6pL/cPzokkTrxEZmcxXItDAxlomSaSRKTOhkbH3/q"
	@"6JNTx08P7hrpSApo4ETzEE8ERaQMhed1YVrdpaFuNNdyH7AEDO1uKbMTUvKqbC0bbs43nPNWxCepIRycPTXVmt9t+tV5DzFhbeHr"
	@"tNuN6nr2S9cScNQgJKDQwG8PGR8e3TOw5cjsKURlMNkEbib1M+3GwdPzL0y2D5yRWQEySk/fo+xdv+zW25CNN6p7iy4zRTAN/I2B"
	@"390XZgFghUYDkXpxi3CLiVf0DfU1MAkjZEy1XonKNHds1mYFFC4y7Vyo4ixvO4YykASSl0TnHzk1/9gpWCABAxFAxAoDTcHwBsQw"
	@"TEQQJgcxxpLAe58QhraNDeyemHvxJDiFgZYAVThIAs5sFSnBK16SEji4DZ8Noi2xA0lBCEoMUWZO9zdOffW5HT92+8DQkFNnsYRD"
	@"7wI7Lofna0FHTQxOXVqr14eHhw/v21+pV6sj/c20pRSI0bJAGkQqATSpL2kFXqreuOT8gn32UCEy1i7MLzQXmgZRjEhcR8gL0enp"
	@"qcm5mZ0D9bDqMNscWPhJdPVnrhn3bLAkJlIm9TReHdo6X91//2RHdGGxKdML/lQnnWrLnM/EXoxRUi/Si3fXs/694yLNAC6WWwUm"
	@"a56GwDv0zURBHopKX6V/pP/o40eSmUTbrtZXCcFwbaKezrWbJzvKlAY3oo4BDQKr8opy8MykMoFYxRsiFRWnZFiFwuqKoXZDZMOs"
	@"D4soVJnDnC1zR7wp6e533fLU8YWBiZHKeL/2ldV7WmwuHpqdf/IUdcA5A1tmxNdftiNhhV1GAZ3LzlLo5apAxSkYC49Ndt65MFC/"
	@"ZrZ1hsG+gEouezK7CiNKIE4hgQRDFGJpfOvEwvTs0WcO7L3l2rget12bSYxmWpUuwBtpoyhvRUWouzewXAx95aSYkCYisWproTn5"
	@"4rH+qBaLrcYljqgjyaBWKmQFWd8iQMQ0A5lAuwrNq4FJxbSzrJ21wIKU2BOzxxD1VQ75g5962kTk0xz/CzJkFKoQzUboLiP7vxl2"
	@"+17I33MAmy5EBWxAGJbJWcFNmAIlLJ6aVy9M5ObayUKn2lcBUBnui0t2cb5NaplUWVTFB5vvQCADI1A9W529TGdRFaIcRAFClCwg"
	@"VZ91bgUKEpSI06BtQiyqhoIULxQkpHPSGLp969X170mazkQ2VQfxNh0cumHnYScLj02iS8L3JaxITiMmgBKDibwaUoVmbG4K9KE8"
	@"XI+HyjqAvmvGGtTxsVHnVdfA3RdPKWddFJ/x+BOU1fukMtI3MDTUnJo79My+3TdeFVVsIgkoE8nyEBB4LfTneqNeufXPTG1h91dG"
	@"5UTsHQMemNi6bfHIbF/DfP8tb3zLTbeXI9NutSbqAzsHxtM0tWxJ8rJYMMT8EkRAWXNi7Q0OFKlQVmGkrCnxFbv3AkRUDnqVYVwa"
	@"YSqs6D2BCarwl8cT2zPu53c/L7MSUAb7ZqigQrZqXMu5hkJhyIqThVOLkVpppjydVuIygPZ8szXbJDIU5Km8ok52R1y+cmS0f/DM"
	@"E8fmn56jTCv87K5JXhaB14IdTVRJA6UtUSaHLeLVeQWLKDFFYFV1msm1W2aQurJUrxo8/uw+62CV4B0BrlQb2D2y8PikFMWcTYSR"
	@"S23TQDzH6kRhYYajaNfg4I4RO1EvDdYoBkZN3xUDqW+oTwPHT/cw7IpykGoYYSbWbJhNibyKRHZ0x8SRucXGzNyRp/ftuOFKWyo5"
	@"eFUxTCyi62f9q4eHVwOBwtAZM3dLeqmqilhlo2g12osLnWtHtv/shz/85l03cFtYwOop7SSJ88SAGoIQKWUMGFmHZHkrYJP2SwGf"
	@"afzAiIOqJO2dYyOWVdKEAFYfaKAK9WY6OyrX3tE7znkGcBbCaa++1BcBUEsGUPTZt3/8h+Nr6iemjy/smzz54JHFp2bQAhmrYtBO"
	@"ZTIlYwFoy0PUkHGaYpy2vOO6Xd9/bW1X3dTttvLYic8986V/8zlN5JWtKy9ZQDMsIjTLKbqEv8WLTwVkvIoRZi/KFJrDTDDKEav6"
	@"TrkvGhmuzx2b4qiiBCdpajyVAIsQNQZaZt14ozSrbgAEAViEUN5ZH79zb7RrkIdMx0jKsijNTtocGB6TyDmXqIbRKNNllIOuSVcp"
	@"Jh9CC1T5oioqxljnXW1ssL5leObYqYWp2f2PPbfzxmviesmzUzhDEJHlNMm5HGI+OLDBPRnUB4wxucQKQOR91gRqt9LG3LwKuCVX"
	@"77rx5q27cWZBYJVY1UeqhkiJoZDQlM76GEKA0lne0kpBhxOsyiLq1aft7RPD1XppYb5T6O50p2tdgX/PC/SOV9UBnIUpf/WzuQDe"
	@"EB8y+EP795NW7Ui06y3X3PTu10/tO/nIH32z+fCCN4DH9NNTpXIllN0F6iK/7T1X3PyBu2h7dWZh6vTzh5IznROL0clvvggBdZG3"
	@"nE1Wkgu1ZvLmCCp+uTwsMvla104bc4uxjKZKIM1xMRCQgFhgwjgT/MTEeHu21WqkRohhOdN1z2SzAvRkI4z00gwlE8BQr4h3Vva+"
	@"79bOuF0wbfKJ98yeDHmKdHBowIM8GSIl56ULbo8lHd1clCkwXyusqEBd4N/0ntm2pTN25fZmq9WZWkhmWocfe2HLNbv6tvQ7iPqO"
	@"YZIVHD5FUpFV/Gm9u46IVEVEVJWNZaZAQJSmqSoWF5rtRlqrVkxJG2mn1WwOoKwsIJCDY1K26oWIhDnD7EChyko+VIQCtZHSywp6"
	@"wq9mTXOiVLR/eKTa3zc/31GwFI1locKLLbVjeqard/R6AC8/1DaOhVV00b/wJ4+HmvTTY7ztdTu3v+36d/zDH3nqT79z4EvPQ3Dg"
	@"q0/ZUkxMzosZKb3xY++oX9e/71uPTz14cu7FKSwulUgoGwh9BVMnVMTD8FmJhjXoV2eJv2Fi30jnj0+Pd4bgvVgiJhIypFlPw3Dg"
	@"Eu6IxLV4aM/2hWeOGK8MimGTBHDBhGRtkG4gJIoQE8sBQgwVCsD38vZBN2KnMavkS4Yt2Khx3pUHan21ejMVYRuJizwnTEpcCOV2"
	@"GWtVUWX1JJbYggiQrNtMCg0EEjuvvuJAex8WUk702HMH+heHR3aMRqXIi9e8vdDV110iyemq+SzTNFNAVYJrLUUV30kbjYVavQ6m"
	@"KKo0Fhc7jTYrt9tJHNkUXkgA9eLIGDJISRWwxKTqSPOkJs+llvrSa0+drotbXdL8ZVUlJqfoGxjuq9dOYorIChx02X2ly86pd/SO"
	@"y8ABnOPCkagJwlZBdYOVveopOX7PoeN/fajv6qHrf+CWuFR94e4nmpMNoAFmLvOdH/weP+fu/b/+Qk6nACKQYwMmBOJeCVOmZ10F"
	@"WgtEpMu4eiikBB7tqUaaeM+ewKQWMEAGlwyVFVYiIJVOdTDesmv49P7jxAak0vGBvIBULVEaVh5UtoPeMKmqyYZzSaAgJiUFa0Cw"
	@"dOYXPRKyZLTEyLCIIm6wNkAG6sV4kAZlecUSTn0lMY6qyWaAWVXFEFEQ182iXUFM267eeWz/kXbDlRBPH5xcOD07snVsZNswyuRF"
	@"vaZQiGpOHcFZ9UwzHswg8GsD9RBl2uxEFinNH5tbPD7VnJkjy9Xh/jRCK+lAEFkbm7JhbjVbHTgwRR5OApBHQkM5AH5zRjaASFhp"
	@"meBiF1Ap3G4Ia1sjOFAiDfABImJvvDfS0WqpNlBGrhuvTFQwRiiDQqtJCL3eaO+4PBzAOS0cBbgnERgkKgZgYU8KwwyvC0/PfOfw"
	@"10Z3bEHQhyWIAJaf/spjswen4GHrxifeOxBEHJtsutUD8kofSV3n5yARokGKFp2ZJhwkVssUzLYUs2iUW/QALVc/smOcnJ88fIIN"
	@"p4ttAMSq4lMFDXJ591Bty3Brrtl46jiagJIJ5D0Z63OgYAjWjRjeHW3IVFLZVqbUdSLyqomkiLgy2JdSZosloFR0ZeMFXSOdXKiC"
	@"hdoWszB7qBAbJrB3HVcaqF1x3VXHXzgk860amWSxM/nC4fnp6YEtw8Mjw6VyzcOn4iR8qEg4Z8l8gCqZYJaZyYLF+6SZLs7MNs7M"
	@"d+ZbutAcofht1962d8f2548cPIrpqVbTd8CpzB+bHL1260C5rguyBC7CEjcRASpLfEQayIG64aebvuBGldSxwJmgP6ZOPcc2iksg"
	@"MBmn3ihUBUwqYKiqDxoyryzg6B2vXgDacwCv9sUjITZKrEqQILpYrhhNNXUUmcgvplPPngSII1IGhPxiOrs4ZWHE0siu0bSVTh84"
	@"Y5ERyQf2KaHzeIuE/mMIw1tTi7HaprGh8BQYHooShGphtkAgR358z7a0nepp51oJlEQ8+jBw88ToLbvNRJ8rY1hLJ+vx/F8fKHSJ"
	@"SVnByqTiM88CC7Z+Pp1/fmZ4y86GtlgZRI4VZWv7q06zsrhAeRVMhShU5zXDYmogz2DNAPJkYGK2RMa1Oq6VinOtNKlF5T3bdx1r"
	@"HUxbScSRMiVznVNzx6crZ/qG+2tDfaVqKSpZMEiVAmUFw4AZDGIRSp1rL7ZacwvNmQW32EobbSs6EJVuvur6d932+hu37jCJv2vn"
	@"3iYkoaivNjA/Ozc5N3vlzt31Dqn3jtkHFqhVlR3O9OCDhuRGnKNLIgHdzjDLAJTUKROR8WGHvMQAxzb0aIhY1DORZvpWPmCEfUDS"
	@"as8B9HxAzwG8vOyBSIxCPQkpM7zAK2mnI6QkCq8JbTdX7L2icWR+6tiUATkVMPVP9DepKWfSyQOno6hk2FAot0AYBbn7eTqHpZMx"
	@"wOKpGdPSaKDk0QLz8hNcXmxRIqgn2XXVrtnk9P7GDEpaump45A07y3v6kkgSzDvvY1Mdf93uhYeP6IwrWphEpOJLu2uDV29rTM4u"
	@"PjPpEyLwzHdPjNyyTUZAqcYCh6RU7ac48uKskGSmfTUZcbCTWQANDsVv8gqGYU+a+Mbc/OL0XHO+kbQ7Tj2RYVA1ijSRwEAnShaG"
	@"RH1TpptT06fOmLK1sYnjKIqstUzMygQlOHVeOs432x1ppVhoUSutKm/t77929xVvvfGW67duL3nfaSymgKZ+uNQ/PrazxGUzPu63"
	@"UdulaDvDJjUgYoO1VCS7QK1YrvpLK+y+Fm3vpck4LToTTD5r+DBIlIQjGrl23D5eThfaSECGvGejDIgs0Xr2yj+9o+cANvTY6zgA"
	@"tdCsSK3iwnMXZoLFYQQ3fvDWbW+59syjx87sO6WevEjAMO6+66qr/o+bDj7z4lP/67HOU4vMVsiqCisJZdHv+cvIlSBKocfoTrdk"
	@"KqFtVfUthSeshEVm5y5BWZxUnbAZuXbblndcO3tsZvTGK5M4XUCTRK0lJoV0or7SwM7h2ZnTDJZAuiZSvX54x3tuTEe4mkxU9vRN"
	@"fmk/taycak09fqjv+3c20GYGeanXK0ysaUE+TKvL03mtPiwPgAEIQmVjk1YyeXxy7vR0stgumziKo7herUSGLUNEUudZXCcVp8RG"
	@"1VgyhigyJVXxLe9aaYKWqAcCZgdgtsoEcszWRtxKR231yqu2X71r13W79+yoD1ZVpdFMCWrYCQ3UB0YGxlVNu5MykHa8EkXMgkD3"
	@"pLlcwDqBYVeE2KXZ0iVxk0+g8Sq3TsqkIX4I4mkQiyaag3fs2N5/qz86f/rb+5PDnTAEmDWx8/4Qac8JXIol6MvbAVwMmVRA2XDo"
	@"DNbK7BWdxHtXv3no1v/XW/vj6mN/8MCJbxyEQ2DjDywMT37ukZlm44afev3bb9/z5KfuP373Pm6LJVIlbwAC3Hk7Lyp6xKQMLGLx"
	@"8Gz5dUPO8QoofzCvRAwlcMFbQC1OmiW/58feeOrAqbmDx2MvVGLHwaNwItKiJN7Th6dOk1iQAmnpytrEe29Y6EvSZNETVe7csiW2"
	@"Jz/zArVp9pHjtSsnaE+17RvK2tdfJ+8oyNZngkwrzWWeE1DuodgoYtipY6dPHjuhqgNDQ/17d5eqFY6t2jBaJRBlUddJfLuTtn1j"
	@"sbE432w1OqwoI7LKFgZqlSGkDipWvQoTsYCFLSCLzdt27Pnxt71nrFTlSF3SidpNAcEaFY0QjVYGh2ojJNZDwPAAkSGQSt5P1tB8"
	@"VwJtEF5039gv5w4nKIfecmidWLCPMBs15obd2J4dV141NvXNw5PfOqgtIoYiEI8QQwjqe7a5V8k5F4e58IH5q+nPURD4GyIhn3ov"
	@"Yz+0447/6wcbh2e+/u8+t/DdmTAsWtvVd/U7rpl84XTsjDrM7Zt88VtP1Xf2XfnhO9NSOv/d0yKAMoV5Ho3OYwpAOR8/EwRmvLzl"
	@"jiva0iRD2gV3pIyaIIs1idkTCGJJUjiB7x8ZjMqm2VxwzhHHTEYcvBIYnGjjmUlNWdVHW+IrfuTmdFgTbYGNtyYVP7RltGTtwtFp"
	@"bWi60B69asJRJx6sDO8aT1Q0jC0FWPtal3l5RGzU6cnjJ5oLja3btm3fvXNwfJjrpbQEb1R94sWLeoHz5GFhy6XyYL0+PDAwMlSu"
	@"l1PxnU5LVRgccK8EogwNSwZshAGoAbv0PW940607druFeUnbEM9soEzCtag+PjDeXxuGj+A4UgSRNYBZySgFMJVmRLFZuX8F4ehS"
	@"2acrA9CVd/tSBpCDlLo8I0FJPStIWGGIvMXnn7r/SHNaGZ0IQ1durQ7X54+c0lauoKDKFESwesclaYIuXwdwMRwMVgZUYwV5iJWx"
	@"9+962z9+z5FH9z3ya/fijIk4BryITty8Y8tb9h7+1gvkY7HKgC7QqQcPYYjfcNedh7/1fDKXkDGqziyRQp83BwAAHEaExfidb74m"
	@"LYmD52IyloouY26mQAZsNCAylZVT8vXhvpGJ0cV2uzG/CC/MhqDkfVnjxecmpeFQox0/eIPsqSxKk5RFDcNUlJpIB3eMUSdtHllw"
	@"sx3nF4auHN5y3S6pR55BoKLzq2s0TZc9eMzUbLc5shPbt9hKKSFJNHXwgJAqC7ESg4hYBYE6yDnnncAirpcGhweqtWrHp+1OGyaz"
	@"xV7EgFnBzEQklhJy9Sj+3htumYiqCNU6YoaNuTpcGxmqDlsu+fBtWZ1NJWjPBMNPOW1S+JE4l8gphAmWpLa63dua8kPLJLm6AEVG"
	@"xWjQbQCrKmhB088+ef/pdCFik8DPoVnZOlgf6p8/cJo7YqBKEJjz3Hda3vDoGc1eCei1kkMRwBCfpfdKVI5uecddk0+ceOI/fp3m"
	@"jFpW52AYEI6NLxtYCFKFqBqwoYbf/z8enP7S4YWpRaioJCA46HnMyAtCACIVMTCLR2cXDk9Gtw2lPsH6ZPQB1a8KT8QmgjAxpT6J"
	@"Srzz5r1Do3Onj51qzzYi50WZK4PxcN1NTg+/YUd87fC0m4e1BDYqqqmBTZXOoDF81+7Fydn28w1neOt1V2G4tKgtIxwYMjNO7ZwX"
	@"Z0UdfKkKJ65aL6nGibhwgkRkwySvZCLoFBQXiMPwqyUGqVfvxDOb+thAZaA+ffLM5LGTsbGREomqKBErFMzCELCFGakNRB5OvLVx"
	@"xVbqcb1e6jeIsmxFFeQlN+nhSwPfGuVCX5q1rbs3Wpfb82Vsb5sRIi4umBIiDwkiOQKJaKa1ON9pGWNIYIU8YdbPjd04uqNzw7FP"
	@"PyUtGGKBBmXlXk2jVwW6cA7gtREIFOQqiSqTSiv91n/4nE9SnSUwWaPlyLaSNoCOb9q6oEy0IJGNHBjeg6HzmHn0VGVr5c0/+/b9"
	@"33ju4AP7mY1QqMrqeVpxKJ9z+GneTz9+eOLmYWMMuhjSKIxCQRREAjAl7JkZYrJAzoNYQ4GltmVwx2h/MjnfPDU1t9BqtZ2rA6MY"
	@"e932ebQiEHtDICHn4VrqyUep1dl+v+P/uLmSlrZ+783JEGaSSQZZJQ8VhgJGYASO85ni5QiZojsq3gNKIVfQjApJs1hYBRTgPMip"
	@"frxICMGDS2hLwhGP7BiLqvHpI8c7bRczccbNFpR+SJwQtCQm1lK5VqtX6xVbYcTiSV3IK9QAkDDQlomOARAJWlsUmN7CGPRqftMV"
	@"PY5u1s/uJvCyy7icgE8JjsjIUjahhubajUZzkaxAYDxVrHGkczI7+obtg9ONmS8fiJREBUQh+SOCFnhQVcrHvJeFDlnuImeRpp5D"
	@"c0k4j0QWm6QmW/PS9BzAhb4VXj3/D8DnSiQEgIVahxeyfxMnCVrsPRGg0tTxkZHyQKU92ewfHGguNDsNIQIbEq/RQGXs9dfs/+6L"
	@"AIyynM8xgLDgEJAKAYLJR45NvPs6jIJiAxEm9gIDePiAcLUwPkS5YUhKAuaQMyyiqpcOQWpb6gNbB8Y74mY7sUtaU8N+BPAdURVx"
	@"SlCIZ6USl6tx30Ct1l/t6+8rV6ptNDsujciIeE+BXpVEIQRhwfKncUWAjCUt5oIaKDBHUBiqpqKeRFl4TUHAWZFrlKnAt8nXtgzu"
	@"7K8c33c4WehEluA1UgkSklHZbu2b2Dm6YywasGoVIgInbD1BJVEPhQVZJYHRTIWXMx1kUFaVKTR/1o9+BMyZSFrGsxSoHQAocZgl"
	@"0bz+nyuVZ6kDBCBjwB5QpNaamc5Cq9WkKkM8FInXyBgHmeX2+FuubDx/snOgZUxEqiJrBByRsT7Mi2WIKyVwGFbRrHEQClt6rkzq"
	@"5q2/CdTfWacK+XBIwYWrr9CyXz527FUrAb0WMgDV7rFOlUy1NdwWVuG8EhkQLR5p7PvUE+5MArLzcw3ttEFEoqzKyvP7pv/0H/5/"
	@"dTE1BIFDeMzPW9KiGY4w61PO7z/T3D/lav2RjYyAmFIiCfzyoEAhj6AEmd/uogRI16AAVJFI2iGJK3G1Orh34vXqfNrpNL1rJ21O"
	@"vFEiazgyUclSbMiwU9fwaTtdjIwNu9ll67WrGX021yX/bV53GzLiz1AjEhCn3pVr5b3XXnn4uQPtxbY1NlUI1LAtVeKx4dGBct2o"
	@"dZ4iIQYcUWDwp2AVRf0S01o3oL9bOoa6TnSlScoSGgJT3jIgLuh7aONZLSUilTAgR2BmNnxyfjoRz2zTQKxK8ColYiavfeWh27cv"
	@"Lh5vTDZRQ2VLzWyp2PHBUqWUdhI501h88nQyleZPNbussSAcehpaMPJtCq5wbg1l4DdcuhnBCgtVkMs1WWU9SbVeE6LnAM6Z9d/w"
	@"xSBVS6TExM1Tc4/f/RgMiMu+kxrRMP0rykBknOfJlInSUGs/n10LKBTss0KQELOfdzOPHx+8drDTaA7V+hou1Yg9wGqC7nrQrdLA"
	@"0KBLdlmL880GmYkB711DnToxTFoFs6lRzQo4CJaEkpJKJ0mJYTjKkugQ456LaLEbRL9e0ZaIAhlC1lZVZoJCOkmnZOz2PdsPP38Y"
	@"bQUbJTVs2kk6s7DgRJRJAMekopLJOWbhuGQdXw0ZUrHfm1lwfrLUdQpr1EtfYkuCvmTuOR3h2OykYzGqAiHhCCoEjUDqrG/9zP/5"
	@"kTv/+TV/cfc9Xzv5VOnaYapFJmY1LEzxotYPt69Mh2/ade1v/qffPXbgFJMJJBmesh7HK5cvfWU+gIqpdYZQznkOKMFLL2Z/lY6L"
	@"FwV0nhAI61qrHPNnSLy62kTth//x+48dONaZaRAhEK55QNkoGIQSwxM8UYi7z9Mzxcv+S5mOuCBJ0rHX727ZTmwjY02KwNsW4D/F"
	@"c5OzL2ClfIrm5JWGmJUgHiRCQiQsKXvn1Tl1EK8qogKvFgEfCaObqqKuF7utd1nXu9b55C2Bg2PLiikFvbUXz5GtRKXG3CJbw4ZI"
	@"NYUMx7UfuOHOPsQcaFWJKOvnEnXznRZjyl3AzQ2W133ulNOBFvhO6vZny/g7i/cv8+6UKaSBoU3j/uzhew/PnrZxpAoWVogwKWld"
	@"+W+/470/eMPrRvtrt77jjgPxzFPpURf7jrSbSJqd5li19rc/8MH3fd/3vuWNtxGZr375PgbZouRDJksIs4DvVTCpnMULFBrsXR0B"
	@"wsWHaj2Hluciz2D4snV9q61YqJJ6qAKddnv//kPeBYyLepADqzEgBaUK11bNSNDUQMx5uolXg3tCl7dxYKb1wnSFKzOL84BGgAnV"
	@"as2iWqUlhvquiLWrscCkzAqIOoFkIwSq7NQKBXMfqC7JK4sylKBhfHj1J66pfv6yYrf13qz5kWvL01K+JgG+qQnSymjfwM4RF3mO"
	@"yERsVJNOa6HdZFH2iIQjR1ZNYfWNslWTnSB169dv5hkWCnKOXUTNmhM8U5fXXaFS2cUWkT174fKwqrFmqjl/eOpUqVT2XlTVq7Qj"
	@"Tg2w2PnIm9/59t3X69xCY2HWLMy9/errhyVmR4ZLUUJXcv/fvevd15X7m7Mnj04+/9Z33rJt7xDUK5FfyiKF1lGuv1AZQBh3y5RY"
	@"PbFkUCijbPEanWy4+OtXfHHuWgarOFc9qOVWab2PJQmQDwaRm/eP/c+HGscWFSyaq6mrQjyLcGGSsuSVzt9j011rMAoolAkpTj3w"
	@"Qs1VOk5ajVZJyRDIEhHbMCHFmkEUu5qxGY9xLjhgRDj4rjCRRHAgxzZV8sIC44W9khALkweEkZD3LErrBvsrJqQ2rJ8su9xFFaj7"
	@"r93ijpohNxVkDBvmMAjGQTa4zWnftqG4P6ZIEVMc2VanPeMaCWtKEJAneJaUkTA8sYExwkaNEaJl5yNFDX8dZybrl+t4aRauS6es"
	@"eyuWnbtm+pkinkr20JkTM80GDAFKokzwBNdK3nPTne+64nU030ZkKTKmld42tOumgR3oCHsaTOzffOO7rquO8kLTEiRJtkwM3vK6"
	@"az1BjEXw6ywMMaQEh1dHTJiUDACjyhkzBhliy2C4AkG3XiXwwlcUzpXlOYdG7PLKAM5xD2pzn6ZBex1EakhtiSKGVcqTVwhEl5gZ"
	@"AMomMr3Cn6/YitBFRSN5U9KAefaxU619Z/qjvnYz8YmLwBBwzo4ZrH/XE7Uy0TaqVtR6MgLryXhioWAtQBZqEFQGYJRYCMII7DWS"
	@"Ix5pw1LPK7lYIpl610pdX4ANh2ZNBnmVjGTaqSOLweFBD0ljUDmeT9un2wtSMgKXGHEGIp5VWDyLqMIx+SAVsLbnlbWM0UrrWcwI"
	@"aKYzAQGJUijBqfrco4iqIANzBY5RJkBEgryAj/jxwy+20g4zh75wBI0Sd+vojg/d+X2ceGFWYiLTUVTIXj2+I43Qca133/6G27bu"
	@"0GaLrfEmShCZUmXvlVeREsNYtSQUSIcCCOfVC0mLhBQMZYKqEcQMsirdEcB5spgXvy3uOYDzYv1f8p5YKjJQEeJ5haZwkrHcCxdE"
	@"jATl8JxbBWumf3J+uXkLRREJfAcAM/sZd/zrz/a1IvU832xpJkumIXsK0iUhrlpzOz2RY3aknkgyKbAQC1MG6pFgYYU1qyxRVunI"
	@"y0ov3Vc/y0u/ImoOrzARVMR7IhKQKkc2LtnYkjHgmGNdSLdwfWffaCmhcmSpFj03daRV8hSTSsoQyxpFVCpbVa8QIfVGU/LKG+WL"
	@"3X9mQmDLV0cKemmjsySOlt1kqpKLKIBpsjH3yIHnleG9ELEaFstjpdpH73rnGMXqvefwxWyIOXG7R0ej1N04uu0dV90QLTSZVCkM"
	@"izPYDI6PKNTZttNURQ0ZwCL0E14dG6ikTqEegdvVCiBQL4lTldzo92z0hT9Mbwu6Q5QMKh1MHAXcgnYJ8Zku6h2DLmDDeVvTUtU+"
	@"f5IiAlg9iBpn5rbcsCOdqDdck8SXKyUvmi9aqVsjZo0nksAcdOczScVMF0w9Zw2RDJFPmhVJwmYU6l1d7NMrCZDPUZwZ8JeZBiQ8"
	@"WILCvDGRd7652Gq1WlAwE1qy1wz9zZve/oM3vmm8MnDk5DGpl48vTJ86MzkyPDQxOGqtWaz65xZPHu1MVwcGrBCLEoOCtthSlQDd"
	@"49erziWMqYV7pXu6Yqnk340hXbX33S4NEmA5IlEpeur0kf/5wJdQChph8AaG+Yevf/0PXHMbNVpsst82qiwwRE1Kvvv8s+973Vuu"
	@"r02g45Ujk90iHjGd7Mw/nZ4YeMOOaHfsNU3PdKCGiZVeHRWBbNINJiv/GCLVK2L82O3baoRD853zOp/VI7S4WBzAxXwlqBj9L4ol"
	@"aguh8Wy2khiZ/iIowO6zviudt1Ut/2ziMF9EKiDWlrajdPTWXQmnPk2giMolUc+ZJi8tGdHVqZ+GGnqGX1TJCDADNDFsAnHA3mRB"
	@"f1dfM3MXq0Pm9V55mQXjzHoSLVlNYqiKIctsJ09NnjpxOm114igql0rkcWU88tO3veumaGwg4Zt2XlWr1Z84emAu9s+fPPTY/mfE"
	@"0sHG5O89cM/dz33n6888vjg7d+OOvWVhqFqYEDwvdZczfCKtZngm0iL6D3vBeRpNXXfQUu9mqfhGyGBMRTBBYDZBtrIcfeHxb3/1"
	@"wHejchSw/1El3j028ZN3vGOgLSpCRCZPHKCCiBqaTi3Mv/362ysJE0dqyCiRehGnEY5i7tnyjN9T2bJ3/Kd/6iN1Lr/w6PNsWPOx"
	@"h1fpEYtC/hxGvz94w/Av/803jwz2ffGJY6moIbbG6HI953PyYJ3D1sLFZr5euUXtZQD5daWu6GhpIGhFVCJYer4VrwKsQnMkUCAz"
	@"Ms2puYmrRuxoyRF1Wh22FJfjyCkH7cXcilLGJkqB3EwDlCdUtIreAgEgVmJlZADJHOHKUAqkxIp8Rqk49a6+bYA08ks+LUTEKwVt"
	@"Ql6Sx7mFu8nR+kJqbSQep46earfSocHB4aHBWqVi2AxK9FM3v/MGO5omqWfWVueqiZ3NtPPMqcO2Hk+7+fsPPfng1L5TaKVerxjf"
	@"dseuq7eX+yu25EBWbF6czstfWcFpJXaWiIiYQ8E6ixi6kEABUJRVunP1MxjWUO7PNj/b//xPVoB1JnK/+5W7T7p5Y1kk5dgODA4M"
	@"l6s3TuwatCUV9WE7VMiYqFzy9fihY/tPNubedN3NlbYjiEBIFMTqNbLl704e+erBxyaq9R+/410/dOebSol+4c++GpCY5yvOXgXm"
	@"DK0VZhMERk0Yu6bsCTLMcD5i861nTz5yfI6IrJI1kRBUxXTlUBm9x6VgWy/FPKPnAC7hi0dk0fYd15q4bU9KqRKajXYUxaYUBRvd"
	@"Fbl3eS5SWl2Y0G5fuGZUv8QxU6QlKx8S2uw+biSjmDNyBh10zxDLDApF88X5hqGoNjJkSkbEqaWkk7xty3Xv3H6DXXQMEKsRVed3"
	@"7r3iwMkjR2ZO+RKX+qrVgX7T1jsHd/+9t/3wzSO7bKKqIGM2mb8VZ7qiZ5zPxGVdlHzcthg3oADJ1YxyLvuTQgKg5H1a7qs9eOz5"
	@"P3vgXlOJlDQl6RsaiKslr6Jp0vFpEpHGlktRx2KS2k/Onfjs84/cc+DxE+2FOtkrRraUbOSdI0Ho9CKOHj+67+DUsY+97YdvHthu"
	@"2umZ4zOf//OvsAfInEctmdwvBsPS1RtnCuLVnJFiMBGROdVI73321FMn5jW/RzXAMAofRUVd9tVxAC+3KnUp2hDbM/3dxeuzcxuv"
	@"WudKHYNmHjq1+IbT9TeNTvtFy3ZxejGaGOTYiPOcjx5pKDcrlF7irItGZwF4WkZ+sP7tvvTXgJWiNfsZROv3+jgAazlrjRpiFVVi"
	@"TtGXmKqtnlyYNd7YWkklZfUwlKrrU3vL1iujJMPVqyqzFZERbz9421v3/9XheUNxuSKt5OrayE+98V07mta1F9RGgjQCK0EUvKGu"
	@"74q28KqSwlJYvWQ1gmegvIaIgh0oP1lRhrIxTfZfe+qRRXIVlFKVuFaNaxVH2mB5aPrIw6cOwMtgpV7jSFJ3pr14ut3okER9VSrZ"
	@"//X8d54+fvCuq2++fmJnf8raSb2qi2nmzOyPveFtN/dPJNNzdmQcHS8CwzkBz3l7hJaKqQSojlnePlI9Md2cTEU47AyrklcPOFDk"
	@"yJdUrWony229rFBRfvV6wmfxUF+KHWxzqXuwyzpvIBiOJEXj9MzELbtc3ShgvaTttqmUbGRWWCtiAr30vZob6mXnuQRs7xo3Btbo"
	@"BGRVo9UZdF5W2ag0BALDKAmTAkyG1Y627d+46XvfcfXrdveNpwvtyblpxGRYyZJP/HWViXdf8YZKSiAIqSclZQZpOx0bGppqzx9q"
	@"nLHluK9DH73j+6+JhqjpKIocAapWTZQVtjZ7iXPOn6JD0MWIgeJ/+RQw64oqSY6DhCGCeBOZJ2aO/s5XPpPGKuq8QX14gCOjUBJt"
	@"+qRpdJ7d6U7jZHP+dNqYJZdWrKnEDDVMzvKxhTMP7n9239QJX7b9gwP1wYEjCzNJknzPFdfSQgfQarlv35OH/urub4I4d7Lnl7yQ"
	@"QEQyWuL/+0eu/aX3Xnnr7qEHX5ieTYWIWGirkZ9545YbJ2r7Ti44BSs8mAwsL0tEszSTeto3vQygd6xrm+DgiaPmgYUjf/3c9h+7"
	@"ZZYXIgM4nT8z2zfUX4oiUSEiyYsSBPIZNEjXjnOXSj3rczRiKSfIyx0kIhSo1rR4R+4ONKd+JOL1M2sNzKA+59YkIjLccO/e84bv"
	@"G70KzfSa8ZveOHbVp5+5/3MvPpAMGGVETq8d2DqkJXIdNQKoCXhRharatrvrypsenD7cSNzrd15709B2zDsXsZCQEoNEnDATrU3n"
	@"tHZ6l1NHZAzWXfx62b9kFbbAJJ2Xs5BxsuUyM6H/ri3jP/2dr0225yv1StsnXCqVyqVU0zDIbYwRaImtRIyIBKriiSiFKGmcOCXW"
	@"UpxG7tGZwy88eOL6wa1XbNl+avLM9918e124A4AhSsdPz4TilfNy/qw/hfoOCUFFMVEvvf26wT1uf/2q3VeODx44cNrakkjnR28a"
	@"+n+/a2wx7j840/7K/jkh48hEAZPgvIp6XaLQoGXEGz0m53N/8KWewrzqhSN9NbNUQEXVM+ype19sPnOmxlFHnGNCSrOTM51m27Ih"
	@"zUWCA7hlnQLO0sztKuxpaP0qtBjSXoqCqQv6qVi5HbmVLCrCYcJrPQcgwe1Q3mJN3e7y0JsmrqKZFndgFpLxpvmpm773b972tlIH"
	@"hmxF7ZVDW7p4ZshINpxFxmjHX90/ceXIlgFn37L3xmoHLCxkLEwsYELKkpIX0mIDVjwIa5bIlgZHcoV2Yg182OHPwL1MahjEyqyc"
	@"lb4zMjpVUmX1JX7i1MFvPfuYrcQqIlBbLokKA0zkCY4hquozTjfPYGPIcGg0i6onOFIG16pVrcbPtSY/e+ixx+aOHpubQhwzGSYy"
	@"ylPHp7uaQOfJjpDJGjcUYo6DM63/3737H5kf/dMHTj5+bJoZKkqgRlsaYvedmDt2ppk1TkS9z24MA9hu0iRaaf0vB0znhTzHXgZw"
	@"KXtvBRE8vCLSOX/gfz1yy/a3dYbKiRfLJB7Tk9N9SV9ff5+EUbVQsAiExQVP6IoqBZaLoHe9vuYtSUzdY3BEq3jxqBiheyl/VsBw"
	@"MwwQjJObtu8c4kqiXoxGUBbh2eSHr7yj5ZK7n/1Of6U+MTAsomKIKUgghPFlDkCtATHXj2wrN91VtTGe9yBmJSOqCkfwEEeO1dAK"
	@"3caX9/iFlIrWGIoWAnGgG4KqqihDIFFsFxoLzVjveer+2fai7auk3sFQqVIWCFQoVavsTABcZeBTA28FBHLESvCElFQYrEREDFIy"
	@"vsSw+rVnHr1yYOTK8kCnsWjFHnnxaJbkqZy/+F+7lAYUWFT7n7916vfvP7Po3WKAVWlqDH3mubnTf3r4+NTi/rk04iyDFPEeagQx"
	@"4ABR9SBSJgqKPZdXBnAhT/MyJYN7bcQReUVBCcpsW0/PH/zsk4Nu0HiGilFi5fnp+dnpWYgG3ksRr5qBMSiDo2T/z+aNl1di194o"
	@"piWUkYIULgllCejyAJ+Z1xuVW/3JrBlnZDZ2plpDdFX/BLxPWIWU1Dtox7Kf7bzv6jtfP7izRqV6pQbnKdBxkFE24ZMZ5FRQieMo"
	@"Hq30R2APgK1hI6reqJBn8XCygvbnJZ7DrvC/uy+wjA6vaIczZawSqkSqrLBArFMLk3O+8eTUoa8/94StlCDiSKJqiZlUvIgQZ5sQ"
	@"6FdZyYAiYZNVxhlKaZB50IBgzlflnCEca8/8yePfPM1pua8+N9d69vn9AMz5JIIQhYfV7jFKmA6VTnhaIMMIcp+akkwzvvDCmSdm"
	@"OsJIARfkEMiIoF6yu8aHJgb7YqbM/K8aZOxNC/ccwCVfujlXzkkBzwbMrCmpI+JTXzpw6qsvVLkkaYeVIoojEzUXm5NTU+12m4iM"
	@"4Y0iXAqt2nXomteBPKnq3PwcMSNI1+e+QbN0optGAt3kbqs/iiXn1QScc1UTban0iZdIqCSq8EHrJhYeapnvv/r2XZXhPi4ZAXmx"
	@"To1TKFTYE8SyGao/0zlz3/6nj7XmG6Qmjp33olBDgRszZ8TLXN5LM5KumwgV7wyTvHlBLXCxAYCKejZwkpyeOTm7ON2y6d0PfHWm"
	@"3RBLDiKkcb0aCISI4ZlSA88gZRMGDnNWD8cQUhKCZjxOQblBCErCouIdaqXvTh/7g+98JR2o7j9+4sSxKQLJaiDXuTYmWeuHQmLo"
	@"Ik0teYaocoY3ESK2bA2BRIwVqonEEvRvEBH6S+XhetUaomwrCF03DHpAlXNtQ3pzAOcjLs/QMrzctFI3swM2GpLarBvLWRKYgpqN"
	@"IYeZAyf694yUxwdS7wBhFjbqnTabbUl8FEVRHEkepkGLgdXwdGW9gi5wT1c3IOe3lDxgD3Schnh+arZaq7I1qoIg4KtLlX3q+jws"
	@"r7MvP9m8WgQYhXTSPdXhN09czU4jEDSQ48MKWwG8xv21faePVvtq/aMDJeZYyVhDlnzMrm5novQ7J1/41IN/fRqtOd8+febM2PBQ"
	@"rVaDCHtPIpQ5C2pDjbGsYTCrmEPQgqIytJTD8NqSwA7lwX+2lblPJqaAtyEEymrDZCw8u/nm3NSZ0620HQ1UvvHcdz/98H2mEgtE"
	@"oKZsyv01ZgqX0eebET5FMsqpbMGkCEKPhsBZgWiJ6E1InSrb6OTUmdZi+6lvPP3kvU8ZMl6VSM9jDzjQW2QrZ0AtCak6QNkQMQkU"
	@"BqqqHsyqPGbxLz7y5pvGSo8cnhHAe5lfbEwvNptOsokVrJzT6DmAzVj/zb+55wDO6SOQIdcIpIxlI4yc+4OcRYEy20Gv5J4O/G9Q"
	@"hWYBONCShaOnx66+goZK3iSh7EtsWE3aSDuthImi2DJxEFoPg7uhdh6WlWN5MngPFIaoa5yMg3KjUQWTYypzqTmzwMaU+yoqKWC6"
	@"RHJIsCRJ1e0AVtO9BcurBIIwEVru+sFtt4zthvNM8FBlinNq7lR9UuF7Dz3x5SNPTKaz80ljJmlPSuNEZ+7F1umHTr/4V/sfvvfg"
	@"43ORk5h9TMea008fP9hAUqlVatVyZC1ik1TNi7MnXpw6uXtih+04NVn6w6pEKksQ/u7h3+KyhWXniCCA2IAMZb3e0IpWawjkGunC"
	@"ybmT881ZgnApPtic+92vfHbWKLMhhUC4bCu1MlgoSNKBTKbw0zU7FohPwyRfoPumJZW37H4iCKsKkaNyqTJ5fO7bf/xVd6qTjR4r"
	@"nU9cpSzrfgQW7jz/CcRUJYiBegIMQXw/4z03b9k93v/Vp08tpl5BDdV2Tq4bhoDDndcr+5wnN9BrAp/j2lJ3HyyrqQctR6wz0fgK"
	@"JnOW9Vsz7CZbRnKg/cL//MYVf/8tPFTy4nysIgmgxkbkqDG50Go2a331uBQzc5AXJxgOXVRVyRTFAxsQBfIj8rmGuzgiS7kFZwWs"
	@"KVVrc7MLQ2MjTh0ZqEghkrzi/DaijyZVwDPCgw9DtUq1RJYh7BVMqfdOQ2dQzUD5hdkjRztz07F89fAzX9dnvVAENuq9eM/wEWvd"
	@"BlV2q6CSPa2dT+9/6JuHn7lqcGL34Hi1XG6Je/bQi7tKE2BiNpoplkjhu7lAdWbQTXRRRlH2zqKyoqrkRZTIsAkXX9utxlxzdsE1"
	@"FZ6ZUpKO1T/90hePtRe4WhWvrFBStoaN8ZppLawx/qrLrjsphHI5a1UiVgFxuMsMQwyITOxOzrf2zxVzynIBp2pXFviEyowfu3WH"
	@"teYPHz6ceiHiKSe/9McPlmM608xWVkCW0TP4r3j/ew7gHLvTl5qeyv+rhSvgpUd3CdKcEbIoClIhPWtv0/WlCmbAkrgSa+vJ+Rc/"
	@"+e2b/s93LNQjL40w6SokRDBg1/LT7emoFNVq9VKlpGRExXshAjFDFVSYFwIgIqIgNswEEHnhYIRUmVjgy/XayZMntS3GxE4dchY9"
	@"0qU/C3Rpt6L66vuV81aBUaqYOAZ7ZW8olNdTTSMy0hc/NHvoT5/85jynMYwpxW2WlJA6sUKGIiEFs6qDwmgQNmZisvV4Jml/58z+"
	@"h07ti9n29fcxY0DbbfgSEUSZyOdRPZRZoKwrXHueDQTNNRZVDQRnALEyVOE6rtNO2o1203XajrwYJUOaeK5X7n7om9859oLtr6fe"
	@"R2CBCmCiyOc4Gl0lHrl2xV0FYFkqRgHCYGUNjKVivT39yBEsgJlElDMuW73wtjXI3gzEpbdfs90yf+bRozNOvFEHmvakTbFsIOLz"
	@"ZEuhXbfEqwP+eZWH/C/U0XMAG2VPL6vvlFGsQU3OuZMrcef2PreJlKmNFEbxrG+ypWktgqrAkwDEwtZo56HZZ+mbN/ydu+YHTNul"
	@"FqF7qI7EKIFM2k7nOnNxOSpVynGpZC2DyLsMxp49t5SxvxGDOBTDg3YyhEVImeAkjesl79zk8VPju7ankoA0j2FDsyGghghddGur"
	@"fUBW/kFe8jYGROqFvBCRioBUYzNbwtePP37Pc48slrwyWxXnxRgCiyUiUoFkOp5Z5RzK8CrsKSOhqzAIKfGcSdnJbNpwxiGy7AHx"
	@"UASVFmhGuqeheMIZfBaBPZuViUVDpUYDw3/q0jTtNJNWkrSdTx3DWlKIqqhH1F/9xv5nv/DYA6ZWgUdAroY6WxRFGdU1k4R26gbB"
	@"RlYSISAkEJQXgoJCNQRSiqw5kcw8EQCg+fQaBK+GRVNVZsy0O5/40uNJ6macwIQaIwsZYptKmvslXT/OuaBW/mWZ/kvXW/QcwAYx"
	@"y8udQsye2qL4Qcjq8yvKPbyqYvoKni3ONEUAgVeFMHkQRIhN48HTz+Ibe3/yDTJUSn0ngskGb0hJ2ZJV1bSVdFptYi5VS5VKxUaW"
	@"jPHIRK2KP5hzt8UBma4+83feE0xsB/rqJw4dGx4fpxIFpOmKjmMArNJyWHe3r6V8TkFJhUCGmuo6LHHVChMzdyD7Fk791dOPfHfu"
	@"aKtq2DB5TdXDMKlGLvsSJvKqpAg92wyDRCQU2E/JaNgFTdJEReb9wtGpI4b6q1GFYWE0WHRWZmbPoSAmihBwBzxtmMp1Tn3q0iRJ"
	@"kqSdpB0nXqFKHkRkYFg9qXohr3G99szs5B99469TZqtGiFQl5IhsDVuTU5EvH8he29Ys8afl0gSZ9Qwq8yJatdXFxw+4kx1mK+KD"
	@"VwhtglfFTKlySvjOdAsATAx1BIVIYMgrRqYvObD/ij7WJecDeg5g3fLZigLFxpc2U2MP80DIy5kKsNq+yLUcJUpgH0LFcxnVUC6Q"
	@"HkrUTrWAH6kxvPDQmeeTB678iTvMeJxqysqWuEMpq+EsJjcE9i5tzjea882oZMvVclQt2zjiJSKHUKiSrDxBogHRpyEhEBEZGh6a"
	@"PHRy9tTU6J6xtuvkKU4OiaJl6jlr7ydlapNGAs0RzXQazyycmpyZlnLkXHpk+vRjM4fn0LK12DA8hAwZIaElwJUsOV+ogkGqaohY"
	@"4Zgkn1pjDf8nEXhJZhbPVKVV4jhiq5lOPEfGljhSJhCpiBcBqXgfTkS8FxWnaerT1DlCGDLTAi8L1chrm+EF5XL1yOL873zh01Ou"
	@"U4rLKip5wCCAMYaYPQkTq2JjBF/XvhEV7frcEomKKMWI7Bl/7FsvQIKanQb8jeirVFrPHgUJHlm9A5igDBWI0FKF8AIb0Jcb5q9H"
	@"nnjhM4Bz9Y09B7D2nq6w/psG6uRvYwrVEbXYceue488eTSZbkUKJzi0bC0ODmn3onHEuGQKFsnhhJtN6fPbFxrf3/K3by9f0N9xC"
	@"wmwQQ0lIATUB/GgiFgWppH5hdlEXF62NbGSjOLbWRpG11pKaQOgjLCGvYSUOKpTiBwYH+vv6Th85NjQxZGObqpMgMqmZYcrY4HTD"
	@"mhsAwAgsSETRV3qqeere5x9qxaHoBKlaQ2Vyar0GbS5WsKpCs9p9FzsFABfKVcosFHklwBOEVFhFlAXsYQAbEXtNpJO6Trj4IgJw"
	@"TCYTzpEuAeIw1hqq6aRgmJhUVcTl4gtZdzh0EUy1erg5/9v3/O8jC7NxueKgnjNeJtXg81RyBjneJEqHTDYoRtBls9vKXgepNvXN"
	@"p9svNpiNSKb6cN554DY0tCD1KEqfBt2kU5qnymdV/bmQcfd633XhA/9z9Y3mtW3Nz/evLDf8BrlGWJibUqgO4MYfefP0kdPtyWZE"
	@"5JW1aBMTzsVoZug6LnUCQ2nAIicmUzZkkun27PMnBsaH6juGvYd4Bkku9ZutgTnTOjPGEFhFJfWdVqfdbLcarXaz5Tpp2klcJ5XU"
	@"u9RrquQgXuAD04TRROYmz3Bk+wcHnIpyXq6WAgi6tgfocgAs2argmU0cnzhzatY4rVgTWRsZD2WRGCSAECKBUaQGnimDtJJCNAT4"
	@"RpFVe0iFsrHngmpMmdSwAuNcuWV0R9mxqBCTqjDDMMEQEYERPk4Do32Y7WKQycr3+WAAMRvq4hQiolSJSqUDrdnfuud/75+diqtV"
	@"DwhnYExCoEhWik2pXg0r5FwvBhv9H4AKMboYcjLMLbSqpfJxt++PHpZZT11z3Xy+patfIlIJ/HtalK1y0iYxr6wodcEmA16TIwiv"
	@"5Qzg5YYGr0jNPPtPViH2WVquvK1ev2F76eF+PDvlMxvIihB8Z8GPf2Xxf8Y8plBo9hVKHkwQVRWIwjCzO548/1vf3vX+m7a+4+rp"
	@"uNGBZIpWuc0SL9Ag4YQs1A86HlCI+rZrSqKAihCFSR4mIiUQC7ERMhGhWq6ePHaib3jA9le8pEpqigdn7eh/6bliJVZKOWeUIBw+"
	@"fSz27GNAvXp4UktMxCkyhjnHWcnNKrEWvVHipeuS05MCnrMoGDkwKaA+q6Vy2ZYoUQW85M6CSAkSmqqhtRCyrUyUjQKYS7MZMCYC"
	@"cyg4hSsvTjzVqk9Pnfidv/r0ibTF9Uoi0DAgIp6JXTbBtyTXEzTJtDCS695sS5o+2ZxaUKohcs5XYA59/YnkSIu4DE0og3KRX5Kx"
	@"u+BPYhh30UIdwSskI0gCqRKt9E20eez/hYy+X3ugoMuUCuLc+xowwQO+6JQaYihqWwbcuImuHQGDyTCI4Cn0bjmbFXhlt2RhldCN"
	@"RVWIQpnC/I8XFSLwAg7/8Xef/+R9/SejflNXLwTO0m8Vy4iZKYxuhbRdJHBcKkhh2MQRRxFHhqKIIsPGEDOxgYGIiINBbajum+7k"
	@"4ROspOJD3ExEQvCBJnMt29B1KsqKrEwmIlBnFKIGHEJsAxJVT0RsWFmJhMkoGQFUqIBVUcYtGrKQ4pClZzjDbEG035YijhyUQYbY"
	@"siE2SoEzAyIaGD4LmiTJ2KY1wGUD8RAzQYRUDbMAMFE8OHT/0f2f+Nz/OulaXI2VROBIhQRWc2bQPBVYBfpfri28FGYooKSeoMpZ"
	@"1YvJM3vAs6OBUq357OTkVw8SmeXWqgAjvAphrBbQaO1umoUbLdD3XQLB9WsSEtqbBD43fpRBDAGHMkGwnx6DvOsDN6Z7OKpE008e"
	@"dtOpICc35PymfyV5ZT5wUHA5rNWOyNrTQedXmdoHF2eePlEbrI1uGxfnHXuKFN4ZZoC8SNBTwZLMSV7Tyj6NQCbrdGYBsoBgFALP"
	@"JkIbs3OzpbIdGOwT7zTkEobygamucn8xBZ03zpVCXSpkJgyCMhjEYf5Ys/ZKoI2DhtoMUYCd0nq+OfDxgzV0RMmogjPqGha5qb7l"
	@"ivqYT1OjagRK5Dkb9Oqqm7PqEp1zzvRBBgKCGhIRJrJKThSVqqtXP/vQt3//G19ctGTLZfGqqpaYQaykgCeAs7NARKX+inKOLiou"
	@"6cqLqRkEiIRYlBjERCB4sIpSWcv1eX72d77tDyfEBHWKi8ZoLc//ciZx4NVrTGxQObh8CCd6DuCchTgEUliysa3baEd14q079/7U"
	@"6yq3DS7QfKleHtmz1ZYtsQIGEiOFUeXNsCSfbXUy5/dZyvWycrUlt9CZfuKon+0MbR01g6WOdkCqIC8ga8CSQfEpAB+V4JmESQIN"
	@"Tda8YOSShwURMDOzIe40W62FRn//IJdLPrBgihgKJKKqSyYgH4UrjCsRd0uM6bJzU1VepTifq9HT8ldWihXnHo0CeXIQHrAAUn/r"
	@"8I7tlX51jhWZiGbesmAQkc+7NRRKd/ncnYJV2YMIZAURiSFCXK1Mufbvfukzn3viO1wrwUZOQAiSLkQgNVDyYZgi4FM9o9RfA4Oz"
	@"klxgE1qWJRXYIiISVmVYMREUJEKksCAzzANHPvXo3LdOsmEVuZjL1usRDp6/BfdIhHoO4LzdQBnxG4Gkvq1v9/dcfdUP37r9h64z"
	@"V9fmkrlIIer79kzsesOVE1dNDI4MG6+tMzPkc1jE+V5b1xoZEAERGWcXXjgz9cyRelQa3DJO1XLqHVPGLUBQkM9pbyiXCQ4BbN5r"
	@"zbt5REulHBGJYlaR9kK73er0Dw0JQ8gzgURzVaxl8vFU8H7lTWL1XpxXVWJeevtaBmKpvbDxbnQ1VYPcSpjoYoFN5c6JvWNcVpGA"
	@"UlJa0j/gkIgUXECBnxJdPY2AulVCKqXYoB49cPi53/6rv3zs5FHT389CJJ6DMBdSgkcYNOYwT6EUpCEN4loJDM0Inmk5CzJR4Ndb"
	@"mo9lhuEMdQxliNetdnT2KwcP/a/HybOq4OKGpa/LOPuqPL+Xs1m7zA365p+QjR6nruqIGqBq7GBc2V7d8s49E997xbQs9HF97onJ"
	@"yW/sX3x2tnO6iSYhkewxPRe8J2uubUUGQIEuLsBGQzWBoephUb9+eNc7r6/fNNGquMW0qVBiISLkSinZKEDesyAKnI6am6QCOxuC"
	@"dOGE5k7Pt1vJ4MTQ1mt2ukgELlIyxG71A6l5gTqQUSt86r3zZNnaKLDfU1emtEKLMTtxJmDl9Gy2KlopRxPAoEqgdrrVVD965Z1b"
	@"JNaspSswnPcRYBQg9soZMxxRTrsnogolEVJxUUyVof4jC7N3f/tb33z2u62IuBypQoSJQKwkPnSNlY0CPjgVUQMDICFXGe2P+0pC"
	@"EvA8JN1qiJQnBHm0oAYgNd6KKqENN2wH9aG5p37za7IggdlvjS266J++zb/YO3oZwIWOCDZ8PwVeXlWwGO6ozqWdo63pB0/UdwyO"
	@"Xbc7PdZ+4j9+pfntWX8moTaRJ1CY4j+PTXgq+Em7XtClsrhmxCuC5GRr8pEjzcOztVK1f2gIJZuy+OyfOTPswX0QB8ihZJVqVcgS"
	@"yw/AYFEhY6w10k7SxTYJ9Q8NehUyqkvfT91E0aogJg0wG4VmAoGwNkIGxVxmyNaoFRRwzBW1OcISj2lRDRNlYzyTJu660ujNg1uj"
	@"RLLyepccQmghC5Nks92BOZWCLxVxXr0Q91cHkgV87gvf+MtvfPu5hblOX6XDAu8MlJjBpAKwEWGQLcQTA+02KSmRVzGRKVXLPsPG"
	@"ZEnCsoJ55gAoz0kUzEToaFrnuj7feP5/fEsnEyKcP9WvVyUD6EXuPQdw8R9ZcSWAAxkKJmNiSaSZtK9/460vfunx2a+diLiKwBMQ"
	@"Sh7nGZVNK39a6r4qyCAvZBMTWeNN8/jc5GOH54+erpRLw4ODtUoVRIkkKTlRT6pMRsGACQPAWQVouciIEqlhAHFkY2PTTtKcazLM"
	@"wEBfqk5JArloQE4GKa1goTO14eAAVAF456MoImZVIV23XlxIExelnmWJUf4+4YAIghIsMUCe2Xb8m4f37KoMsM+1R5i7pRAKMo/A"
	@"pAwSIiEV73wcleq1ft/Wez//wH/8v/+fuz9577HDp2JbM6W4UqtGJoaQSMjxWJQBCzUMZgpl/JAycs5/qeVKWQ0y7NYyGpKs/lME"
	@"9QoPo6riIMPxgHm+/dxvfTM92o4NI0srL0aL3zPlF2Ety1yi677IDgUJA0oG+Wh+ULNLtbn3hr2H7n26eWiRYFV9ntobzirTel4d"
	@"QJcbyJUIMkudNa4DT5sE2+c1PdaaefjY4vOnTEP6ywNRtUzWkHqoqKoyK6lRgoRp4yABpsGQZc84m9AeLpVLIpK2k/ZcA6r9o4NO"
	@"PDKKnlDw54J1rnBOAQVE4KSTGGttbAGhTZ7tWhnA0g9ZP8GQskIhOmGr79x+Xd1nMsnM2Xo4FzMIk75ErOIJHpqyarVUHayNtBv0"
	@"15+577//f/7gTz55z9SpOWLSGbfwzMn550/pyQanphJXothGHLEQM0E9wedY4QxMpHmS5X1aKpcotgKlwGAB7WpeoFuqM8xnEOmY"
	@"GXQPzTz3299Kj7QjjjW8elEyKW/+8e+5igtpRXtUEOeoZ6CFnroFXNbTJGBWZr57Kp1KAAgcGBAiNVBYiFf1523Ba5VEul8LvGBM"
	@"AMNnyHNVYuKOWfju7MJ3Z83Y04PXbxm8ZaJ61Ug8XkmNc5I477yDd8KsxBzqOEoSAlUCSIWJhChhVIf6VbQ9u3jq0NHU+4krtolx"
	@"3nlrrYjkYXXeey6cFpEXn6YpJ524ErMylnHqLY/xc+oO5bxbje7mQldTVxEEDARC1vBi+/qxPWOVfl5selaCZnycRdYQRuk8eSeG"
	@"bSmOKnHZJzi879R9X/vK5z/ztReeOAzAshVIaAYbBU535k+fmH/ohBmwte39A7uHyzsG7UTN1zmxPoV33qlXFc9QFfEKZlKvjYXm"
	@"QH9FQeR9WKqGjCoAaZeum7I3NVPrFzv9pX3P//HjmFNjrPOewK9krPD8hki9Iv7FadZ6W3BOHACBsaQMQlCUwAKfWt31uisnD55o"
	@"TTYtWQ+fcQtnBXTg/IlfLNn51eZ/JXlaQLhk9DQgJvbQrJwQI56oDl43vuWWXXZX3fWbxDqv3rs0405A9jthrMwIHKlnAyXyLhZt"
	@"zTUX5xvqTW24Prp3hK0hw8ZaAGQ4r4drJqAIYqF2szM3N8/WjI6NUFDWWYsXvrgoPsNnEi8/X8kFillAosIUKaeGHDDcwo9f/abr"
	@"KyPa6jj1Tryoz6YeAhifyVhTjuLYlDtNOXb4zOMPPf/Nr97/+IPPzp9pAGBjieB94ODUAMgMVTERVRjAg4E+Ux6uVHYO9e8Yqmyp"
	@"62DsSuSNTzURgvdgVdG0w35ox1hcq0iSkKrjnFEwTGOLEomoWmtrXKODreN3P3nmviNITcDLKnwYWyB5BfTilyypWc8KXdYO4NVG"
	@"vBFBl0NuKAIE6hlciSR1SBEoIHSlRNZ5dwDLf1wqKGSRWXevoJstONcbzowLgDJoLK5tH6lsKfdvHerfNsJDZenjJJKUQ2XDQ6Ge"
	@"2955gnfeqliGVbM4vdCcbagXrtnxnROVgSoMGWujuEQ2ygBJ4oXBUANqNVrzs7PiZHR0OK6UvIZGLNHSeEDG6CNhNFdBgJXgyHIG"
	@"6MAAQeoz/h4RIissRO1W66bq6I9f+ab+jhF1Tr2q997HUVSyseXYWKtqGo32qQNTDz/wxAP3P/HYQ0/PT7ayxNnGIqET4rq3rqvo"
	@"RAX3UQGXggXqiEbq1ZG6rVvTH5t6iWulqBTbiL0Bajx4xZjWzaJvtinDjzoJwF1bp1KflNPJxsnvHDj95X16LKVidkAErN0O/RVW"
	@"GF51erXe8cq3q2Bc3+BXehnAeffXawpgXWLnwZT5OMnPIUbUH5stlXjrYH3rQGm0Uh6pVAaqthwjsgrx4hx8RpoGIieNufn5qYW0"
	@"7U1sx3eNDmwfaUq7lSY2iqK4FNuILSsJM4O102rPTE5L4irl8uDoUArRMDlLGaEPZ0gmDdMFULDAqIDUcSata4QU6lmVDCChS88g"
	@"pDrY5r9x61tvrEzUvDVRpNAkSZqLjYW5xempudPHpw8fOP38cy+++MLBkwem52eb4aTZMJSXM8X6zeyealds0N2mjcFlQzGzJbJG"
	@"jTdbq1e+69aB68Y7VfXkFUIAe2ta0BPtyUeOnPjOC8nBFnmA6ZIA/PQixVfRAbykO+85gEvmnnsVk+VldM0MAqkoVJcIJi1QRdxf"
	@"K9VLtm5s3VA5MtXYVGMuxWRNKOAszjfTRkKppq7dt7V/2+v3xhPlhXSxIwnHETOXIkuRgWEi05hvpp0UqgPDA+ValdQTBJzNp2VC"
	@"jYVwOwXJMRESbxBEBYwCDEcCZVJCxp+jtY4d3pf8wLbXl0DSbs9ON06fmj566PChQ6cmT86cmZyen2rmp24AbwwT4EVXZEx4+SF3"
	@"NtEbFMUkTCh4rJBPrmPkhon+60ftQNVZlrZrn5h2hxpzB6bdjANAbIJAZq8U0zt6JaCLt1R3jqt1r7YD0KJnERA1khMkIFMNW1vy"
	@"fgXQTJcspxmze995/fhb9jYHdc7PexWmklfnoQxiYstWvDPWjoyPGBaF90QCClxqOVePKEGICMQS1BFAgbsHykDKiqBho5QC9dKA"
	@"e/D0A7/yWUxLtp5VQbwlw8yiIMBrRqUHnAOT28VXwaIMFYI3mfi8ESVwSiQSlsSBlzXDDVHBPq3n/jboOYDLc/fMBd6mywTgdU5O"
	@"86LdLgYFdlFkilRYGitjJjZMlP0nAFnCaKsQS04hARBZWdTpJ09Ov3hqoL+vvm2cK7FPUxUlIRZmYRIQk5NEI4lqZadQNqG8Ewbp"
	@"CErwRKIswSOxBhySeoYQPMMTKxETi6cy9/Ud40f/6xeTg02Csd4wWRCYmJkNmwBnBUHUK2U0oBxqOOf0WgTVTIaYvAEv2bRBSHAs"
	@"UQwxJMYoM/MSGR+AnpW+mB6rS9p39gbBLmofcHGemWahaZYLMAgZR1sXtZtKBkfJWI8zfUjNge0GsEQW3D7TOv3U4ebRucHqQN/I"
	@"YGxjcU68I5LAkqyiaZJWKlUTx6Qa1OkjgAN7T3BAEtjVWIiUIcixk0qGDKCiWqXa8Gz88H+7Z+bhk2SIVJkgGiTURFUlzDpkdJ+s"
	@"GZSX9Xw16XN+aQo60mH38r4RhaZFlqZIRkFKvcT9rJ+vZZODvaPnAM53WPFavc8omwDWrpqOLmNRW6ZplY36qob6t8k0a7KRZFVD"
	@"lFL74PzpRw8sHJ0pp7a/XqvUShqJg1dVQ5Yct9qtWn/VWiPis1HkkH8QO2JWZjVCLIEhWcSqJ/U2TEZpWouqw4uVh/7LF05//TAb"
	@"UsnGBySTLc7EuLJx4SVpNUDpfO1iePpo2RQbFfzdUFLl0N3o4tE/Fypyl7XP6DmAFXfhRXeRLsVk6vIpoWZE+MjA+brsTiJkM8Zr"
	@"lCmCUBdBPUzuIAQQzuQKDBROPSwqV9T7bhkbuG5rZUs/16OOJh1xTdeOa6Wtu7aCKQiyB/2Y0A9m1cDuIKRGfaQpxHuCJyvCA1G9"
	@"dCJ99De/PPWN4ya2Ps3GBjKGO7Xdmrq65pmd67JL0IHJJHJDmC/L+PtyOiDKkP35rhqcCx2hniforsX1HEDPAfSOs75vlojLQp1H"
	@"pasehDXm0BRZBYmUSFQ10L0pWIgJqt4DQA19u0aGrxstXTNc2lFHJW57oTIPbBlCGc6ngBolViIhZfUmaEuBIATvVVS5wrWylKcf"
	@"OvH8736t/dwsc6wKJU+iDPWhIiX5968lTqJL/7T6OHudXcKSKdeu8F/yLVrO/9k7eg7g8nAAl3MMfsmcAi1pL65ZIqHVDkBXD6Pl"
	@"f80I94MoOilJziiBDKDTh9JYfWDP2MCeETNRMeOVvr0j5dFagrSTttQ5oyykDkLKLERMHNlyqVJz5eS52X13P3T43n1YEGOZRF22"
	@"ZM31qAjdKUuxyqVzlHUj+FdmojN32aXznk/hMYqQf5mDzd3D2SYkq6OrC3zLncUc06XlAC45K0SvJQPXyx4u+G2ja9r9TX6EdhtT"
	@"CoMFodxRqKIXd4wCQATqj8qjVR6yQ1eN7Xj9NX27BqVOXI1Scl48e4oSY9vAoswcmTrxyIHj33rRHesE9S1ZNYXdVXDf4DTP7l9f"
	@"yX6uvS66FOA/LzF3ehE8oes1AM4tYvtSMUSvqWZIzwG8ZhP2nAdZu4ZfqR/xjnrfzrH6loHKcJUI6WInmW7NnZhtnZztnGpiESBY"
	@"Ml6ld2P0ntANHMA5zwN6DqB3d/aOc32rUpgqICLDIC9eNyC/ZDLMIpppDvSubO+4UOE/Lp0qUM8BXKpX7nK9RlA1gBBxQOkbBNxp"
	@"JjeW6csE2UgmACram5zqHRfMATBzJgR0KRw9PYDecakkAEGdGIFjuYj9fTaFnEmoBEGxjDJUgrwiAaI9QE3vWOe4nGO+XgZwuYdC"
	@"l9Tdv5zhWvORMuRKZ9mpFORq1AU+6jmA3rFuHnCunoJLrorQmwTuPQOXXszCSzmBAUw+mrbyoUYmBqM99pzeccHu/0vryaJXcp69"
	@"cnlvxy703apLDkByR5DD+HVNWCo2AHJexgNBvY5X70CvB9A7LqWjy9ID4K65KFnOTJSTUnT95lqG7nI2fz3T3zvQ6wH0Aq5LLQFA"
	@"lgBQ4RDWFdV8yQygd/SOy/w4jz2AHuXea8l1XaRxi272jb2j96T3TrC3a5fM1vV2r3f0jp4pu2Ch1Ka24DVWwbhoT6pXL+odveMy"
	@"fEwuTXB27+gdvaN39I5eqtE7ekfv6B2945JxOb0tuNxCjMCUUPzQ/a8rEs9XNw8txiYKJb8VCyv+NZxI9+mcV8rx9b56xWqL9RSL"
	@"KX5Y8eazXvDFRq55eRYuLun5np4DuFzySsoPVVXV1XxVRMTMgcoqvGfNp/oC3O7UdYSlrvmNxhhjjKo657qNMhGdPzau1UY/7BsA"
	@"Zi4Ws+Zqi80vHNgK53F2hYJN/voKl7MZk73aUb3k5/eOngPoHRfRYYwBsMKGElGtVqtWq9ZaEXHOtdvtRqOx4j3GGBEJxvTChDnh"
	@"S7333d8VRVFYbRRFwcK2Wq1ms9npdIr3MHOw+6vj7vPhnESksPveL6OkjqKoUqmUy+Uoipg5TdNWq7WwsNDtk8Jpqqr3PnxId07z"
	@"ct3kxr94dj5m81FFEUz0HAB6imC942Iz/YV5Ghsbu/XWW1//+tdfc801O3fuHB0drVQqcRyrajBS09PTR48effHFFx955JHHH3/8"
	@"6NGjxecUD/n5u7+DPS1Wu3Xr1jvuuOO222679tprd+zYMTIyUqlUrLVE5L1vNBozMzPHjh175plnHn744ccff/zIkSOFG+iOss9T"
	@"uSPsbQj2jTF79uy57bbbbr755rDavr6+sNpwRs1mc2pq6ujRo/v27Xv66acfffTRAwcOhP201q52IZtZ+UVlaLrvkN7RywB6x0Xx"
	@"TAazMjw8/IM/+IPvfe973/jGN+7atStYnJc8Tp8+ff/993/605++5557jh8/XnxgCFfP+aNurQ3GtF6vv+c97/nwhz/8lre8Zfv2"
	@"7Zv89SNHjnzjG9/40z/9089//vNpmuL8cLIX1r9wVNdff/373//+H/iBH7j99tsHBwc3+Tlnzpx55JFHPv/5z3/uc5974YUXQtLg"
	@"nNt8nB6cparWarWPf/zjV155ZafTKcpQ3VF5kSJ0O4zuPGmD0B5rtSi06/DeVyqVe++994/+6I8uLRL83tE7Xv1U8RxCvrqL5qEy"
	@"DmDLli2//Mu//PzzzxdPbKfTabfbSZIkSZIuP5xzSZIUbyh+5dChQ7/2a792xRVXFIULWn6cdekgHKHrAGBoaOif/JN/8vDDDxdf"
	@"naZpWFJYrXPOe++9d/mRpml4pehq3H///T/zMz9TrVaDUwnW8FzVOsLphxfvuOOOT37yk2fOnClW65zrdDrdq+1eZ5qm7fxI0zT8"
	@"ytTU1Cc+8Ymbb7652NvN3xvBkb/vfe/TV/s4duzY1q1bi4JY7zh/j3nv6N0Z64al3aUJAD/90z/9wgsvhEc0mNFOp1PY0NWHiATb"
	@"WhjZ4CfCJxw9evQf/aN/FIxOFEXd5vvlnkWw+OHXi3Tkox/96JNPPtlt94tGdPcKVxzdoWj4rfDXBx544Ad+4AfCdwWP9cqvVPio"
	@"kFH9l//yXxYXF4u9DX4obOB6S+3+17C3IeRX1enp6X/2z/5ZWGSocW1mwWExH/rQh7z37XY7eO7CAxVXvPjrihfDm9f8p+4Xw65u"
	@"8Glpmh4/fnzv3r1ht18zD+a5Dc565q53XIgj2NPR0dE//MM/LMxTYZu6bdB6DmDNvxaG9TOf+czOnTuDDwhG/CwcQBH1h9WOj4//"
	@"7u/+bvj8ZrPZbreDZSxM/AYmtdtJhL8GmxW8yL/8l/8yfMUmq14brzkY3DvvvPOhhx4qHJVzbk0Tv54DCO/v3uE0TcNZ3H333bt3"
	@"7w57uxmrEU7qgx/8YFjJimvXvZ41V7jmOjfY5+5fKa5O+PnQoUPhrjgn+dZrzwH0jt5xHm/WFSHhLbfc8uijj4ZqT4ij13uS17QF"
	@"3VFq92+FoFVVn3322de97nVn/bQXT1ewX7fccsvjjz8e6iehTlJkId1mfQOT1G2Jut1AeOUP/uAP6vX6KwlOw2rjOAbwkz/5kzMz"
	@"M8GthtrOCru5ejNX29bV7wnnHizp937v9xY51sarWu0AXq4d38zGrvYf3e8JrvrQoUM7duzozj4v5G3fO3rHRWqRL+QRnr277rrr"
	@"8OHDqhri6M0E/hvnBN2PfZEKHD58OJStX+4Dv8L633777YcOHSrSlMKmrFlO6f6nNa1VcAAhOA3nHlb7hS98YWho6OwuTbf1/4f/"
	@"8B+GL1rhVouexJredMUi19zesOaw2snJyTe96U0vubcrHEB3zrSxm1zv4m6cJaznD8L3HjlypMgALkxsfp6esp5f6R2XXtOmqE7c"
	@"fPPNR44cCdZ/PZtemKpu09Ntm9ZrEhTFlk6no6qPP/742NjYWfT9itXedNNNBw8eDNa/aOGuDj9fMlNZ07Z2pwLBB9RqtWK1m7m+"
	@"K3zVT/zETxTNifVM6np2f/Ui1zSmxd7u27evu6LSDePpXnlY2Ac+8IHgANar4L1k/rdmr2WDGlH368EBHD16dPMOoGdkezvQu1Tn"
	@"2PoT0fj4eMDPNBqNbsu+QVxfmN3Vpn9N01YE12Fe7Hd/93eRT7du3rMGozY6OhpW2x1Nv2QisnFpe81PCFY71II2v9rC1AZf9YY3"
	@"vGFhYSHU69ezrRusefOOIQy4qepf/uVfxnFsjOk2qSscQFhbtwPYuE2yYj2rM4YN/Oh6m38WJaCe+esdvVTgXB4hEvyd3/mdEEJu"
	@"psS/2vSvKLys9h/dz3+SJM1mM03TD33oQ5svBBWNX2b+vd/7vbDal6w8dPcDilbnagO3ntMKR4isf+7nfg6bhtkUaNqhoaHQ9Q3J"
	@"xMaGfoUNDRu7wtSu+JDuckpoBrTbbVX9B//gH6ALcLXaeq7OAFYY+tVYqe6Eb0Xyt4F/Wu80Cwdw8ODB4ADC3vZMR+/oZQAXyLsE"
	@"4/vud797BcJkvWe4KDeHUka3XQg92M3Y06K08uijj/b392/SnhZ4/7/1t/7WBr5qde+0wPt3rza8WCApNyjIBPvonJubmyva15tZ"
	@"bbCw/+Jf/IuiS7Fef2JFq7x7iiJ8e3ixWG13vWt1DB6uwtGjR3ft2tU9HLDiCGChAAPtbqK8ZI93xd5u3PVZnQJ2vzNkVwcPHgwl"
	@"oAvWBO6VX87hwT1jvd5x/ubszxVRgaqWSqWf//mfD3Oh621FUUQOpjCKojB6evr06cOHD584caLVallrrbXB+q+5md1rttamaXrb"
	@"bbf9+I//uKpuUFrpHkBV1a1bt/6rf/WvVLW7wL2C1aCbZMY5Z4wJecPCwsKJEydOnDixuLgYXjTGBLe3wWrD8lS1v7//P/yH/1Au"
	@"lzdztwTCie3bt3/sYx8Ln7DebxWnICLGmLC3zWbzxIkTBw8ePHbsWKvVCi8CCD4AyydsV5x4mLjevn37T//0Txe8reuts1wuF/6s"
	@"8LIr9nZFDrHmX4vqXPEz1qeNW5GRFHPRF/kk8KvI2XkxOx57Dk9vBZXY+ablujDG+pxc9XO+vMLovOtd73rb297mnOt+aIttD6Y2"
	@"/IpzLhjue+6557Of/ezDDz987NixJEmiKBobG7vuuuve9773vf/976/X68HsFga027usMNA/8RM/8clPfjJJkvUesBUUzT/3cz93"
	@"xRVXJEkSoDUrzEq3ZQm0E3EcP/fcc3fffffXvva1F198cW5ujohGRkauvfba7/u+73v/+98fig8iEha5Jil0OIUkSd75znd+5CMf"
	@"+b3f+70VZ7TmvaSqH/7wh3fs2FEQYKxnB0NobIxZXFz8whe+8NnPfvbxxx+fnJwMrnRsbOzGG2983/ve9yM/8iP1en0F+9uaz0v4"
	@"+SMf+ch//s//udFoFPys3e8PbHQPPvjgo48+ev3114dLsKaBLm6G7hsyxPLhxeDeuj9fVSuVynpma8Vz/dBDD506dWrjLb0YjouE"
	@"2/yiM1OX2wm/Kj7gJUl3N3mPdtPzBgfwqU996qMf/WiapiF+7972grQSgPc+iqLnnnvun/7Tf/qZz3xmBTNl8St33nnnv/k3/+Zd"
	@"73pX+MDuB3412X1osb7jHe+47777Qkqx3ikEE7Z79+4HHnhgdHS0uw6z2rUEe2qt7XQ6v/qrv/qJT3zi5MmTa+7G7t27f+EXfuFn"
	@"f/Znwwl20+Csrpt7740x3/3ud9/ylrc0Go0V57V6tdVq9Utf+tKb3/zm4pPXS1PSNI3j+Ctf+cov/dIvPfDAA+tduzvuuOPXfu3X"
	@"3v72t3c6nQLpv2beVnig9773vX/1V39lrV1Bj1p8u4iMj4/v3bu3m8E7rKqoua1ec4GU7UY6BZcQ6Eu/53u+57/+1/8a3Op6t1/x"
	@"w3ve854vfvGLBZtT79g4D+4V0HvHumWEl9tC2L179/Hjx4vneb3Gb6hKf/3rXw+zpkUztjiMMXEchzJFpVL51Kc+1d2rXI+PIZSA"
	@"f/EXfxFAHMerZVuK1QYT88u//MsBpbrmgrt7pKp64sSJd73rXeHXoygKBZ+w1FD/KfzTRz7ykfn5+aJ1scEQU6jA/ORP/iQ2HA8O"
	@"//TmN7+50Wisxvh3N9ILDH4xcRa2sXup4Yewt7Va7ZOf/OQK3M6a+Muwt7/8y79clPvXbFScp7L77//+7xdd+vVaNaG1/sUvfjEA"
	@"lnrP+2vKGL6SFfduhQtwdcKT/zf+xt/oZgJYbU0KU/vkk08Gcs1yubyCIbK78hsi01qt9sADD3TDS1YMYRWdWFX9sz/7M3QhQFZf"
	@"/RA+j4yMvPDCC0WzunuMdjUafXZ2NszEFmjINevU1tpgHD/84Q8HkrU1h8WKrQio06985SthtWt2g4vJr5//+Z9fzwh2r1ZVv/Sl"
	@"L1Wr1eBEC6NfrLagzwtLrVar9913X7F76wFvgs/+3//7fxeB/JoOoNiHcBT+pngl/LXwRit+Llop4c2lUskYc9ddd83Pz6+5mcWC"
	@"C+rAwLn0ysk2Llqjd26t2SUzZtRzABf5pQmP3L//9/++QNNvMMebpun73/9+AKVSab1rVBjWYP7e9773BeDKmsic7lD9wQcfLJVK"
	@"GzSBw1I//OEPh6ShAJ90E3wWxiVEvn/n7/ydIqtY75MLZxAM6z//5/+8mKVazwcEr9Nqtd7whjdgHdRKkXD8xV/8RXCuG0xFiMiZ"
	@"M2duuukmdHH4rHBU3Y427O2P/uiPFru3HoQpOIAHH3wwJBbrXa/1bMqaQ7MbGLgiEQTwB3/wB6raarXWmyYrYGCf+9znClao1wwL"
	@"0GvJmr06i391t+w1T+RUgD2I6NOf/nRhpFbMKHUH6ffee+8muZEL41WtVh988MEi9l/vCJOrBdfC6s0PITAz/8mf/MnG6M+inPLp"
	@"T386tH83eSnDmqvV6ne+851uQog18ZrhK37pl36pcKJrfsXAwEBgJ11zZqq7AvZbv/VbyEfMNrO9RDQ8PBw4uldP4a5wAPv27Rsb"
	@"G8P5ZFlYMfP8pje9qdVqdfPcrTcS7Jz7wR/8wY23sXdc/EePwvuSPERkaGjoiiuuKLiFV499Fp26v/zLv+wG9mxwFICWZrP59NNP"
	@"I8f2bRAZlcvlSqVS/PpqcEsANRYUN2sayvC9zNxut3/t136t0KHczBF6uc1m87/9t/+2QnG3+z3FekJzNXRW1/RYALZs2bJz587C"
	@"FheZ0Ap0qYj82Z/9WTfmajOhyfT09KOPPopcmGUFPqcbiFmtVkPSdr77h0VH9+d//udDkbBbnADLYbWhV/z1r3/9y1/+cmiY96x/"
	@"zwFcLMd50gK8CE8wBP7W2iCWG4q5wcKGUDfUQ5rNZoCmvFyY9pkzZwp7tGJLuweyVLUoAa+uOQRDdsstt+zcubOA/6+ZLgRz/JWv"
	@"fOX+++8P0PLNX8pggz7/+c/v27cv2OU1f7GA1d9www1XXnllIY+1+p3tdrvZbIbieOjrFhX27o7IoUOHHnvssQJuu7Ed7Eblnj59"
	@"GsvVtVYXuIK/3Dx/0Su5o8JExVvf+tYf+qEfCpsZoP2rr3v40zn3G7/xG2maFvfGRfXQXXiHdOkWHuxFcsEuaat9IddfFG0XFhb+"
	@"/t//+z/5kz85MjIyMDAwODg4MDDQ19dXq9VqtVoBHTl+/PiLL74YvMLLupU3AKcGAx3cT2gGrvnO4q+ve93rwhja6rL7igDzj/7o"
	@"j7z3LxdTGEzY9PT0Pffcc/XVV4ckpjuw7V6M935gYOB1r3vdc889t1qAPpzdoUOHPvShD33gAx/Yvn376OhoX19ff39/X19f2N5i"
	@"b5944omZmZnC5bwkh3Px5woV9RXrLGYCQsXsfMcTBYT/Z3/2Z8vlcnGZui17sWwRiaLoS1/60t13313gU9ecbLh8rP8GduDit2wX"
	@"hQPYvBpq7wh7FcK0b3/729/+9reLUkxffgwODo6Ojo6Ojm7btu2BBx6YnJzcvGRrcSF27dr1kjcxEc3NzS0uLq73zvClr3/96ze+"
	@"ysGsHDly5Gtf+1oR0Z/F/fCFL3zh4x//+HqwmaI4Zoy59dZb//iP/3iD4bX77rvvvvvuC6+USqVKpRI2dmRkZMuWLVu2bBkbG/vz"
	@"P//z4AVf0vqv2J8tW7asTg4K71i4w/n5+WazeV5ta/D33vs3vvGN73//+8NE4QZXKvScfv3Xfz3MVRTvvHge3otnJd3DIpeRAzi7"
	@"s72krf8FXnz3gGth14Le7OTk5Jo34kta/6LUE8zByMhIALesiKqKry5u7qmpqTBXtaaJF5G+vr6rrrpqvSehe6To0UcfPX78+Ct5"
	@"YJ544okTJ05s3759RX1/xSAbgGuvvTbkMet9XSimFSTYnU5ndnb2yJEjayZD2MSsXyiIicjIyMjtt9+O5SO7a/IunDp1an5+/nxz"
	@"UhXhf7VaTZJk9WBwsQARieP4nnvu+cpXvlKEFL24bb1NuCR2ptcEvoSPAvxTQIPM8iO8uJkbsShGh/e/6U1vuuqqq0KUt6bhKEre"
	@"L774YrCDq2vBIRLfunXrxMRE6BxuvJKnn356vW/czFYw8+nTp59//nmsquyv/t4rrriiXq8X07Ab7C2WywJ3T6Jtpq++wluIyF13"
	@"3bV3797ukH89B/DMM89sZt9eSZ0kBAd33HHHBz7wgSL83+C3vPe/+Zu/mSRJL2V/bRw9B/AaCUBWABa70XsvK10NNvHv/t2/W8S2"
	@"qzEq3dCghx9+GOvgFMMbdu3a1dfX1w0jWa/nuW/fPqzDjrDJYDZN02effRbLgfArWBbCX7dv3z48PLx6Pau7squ1E7qPTQZ6xblb"
	@"a3/mZ36mSD66u+Ir/CuAUIM6rwJY4c+Pf/zjfX19BffDmiR0oTfz5S9/ObBT9Kx/zwH0jovODayHKtnkEZqiP/ZjP/be97631WqF"
	@"CHfNuk2ofc/MzHzrW99aL7QsMoByubwxWDCEk/v378fLYUZace7h60IGsF74X5S8BwcHw2j0BpRnGxPGvVz0S2Die9/73vfDP/zD"
	@"KwjmsAqoaoyZnJx84IEHzmugHS73bbfd9sEPfrDonK9ZIwqXrwD/9Co/PQfQOy7q4yyYhQL2Zs+ePb/yK7+Clxo+CknAfffd99xz"
	@"z4V4dj0oyPj4+MZ2Nvxrq9U6depUd/Xm5Ua+4f1Hjx7F8oGDFZ8T6jBRFIVO7EtiN8/JJgeStR07dvzqr/5qQA0VucXqCxH+9atf"
	@"/eqBAwc2370/u3tDVf/e3/t7fX19of6z5lQEciq9r3/961/84hcLkGjveK05gN5Ax2spG9ik3S9wpc65er3+27/921dccUVgA92Y"
	@"iUFVP/nJTxadwBWGu4iRwyzrBuTY4Rfn5+fn5+fXq8NssggGYHJyMlSoC/O6Jo8mgMBLer43GTlrRRRFv/mbv3nNNddsDIctkoA/"
	@"/MM/LFoUZ1EN20z475y7/vrrP/KRj3S3XtYc0wt+6L//9/+epmm49JdtBvAa4xrgnvW/rP0/c1E8sdb+9m//9rve9a5OpxNYa9ab"
	@"cQ0m7N577/3MZz6zum24At7e398fQsjVd1r3L66APJ7F3Rh+cW5urt1ub+aJ7evrO693fkHLHELmf/2v//X73//+TqfTjb0pJoGL"
	@"H8Lefu1rX7vnnnuCG1tvru0Vhv/hh3/8j//xwMBAUaBbUdrqbl1885vfvOeeewroZ89cvNYcQK+odxmmCAXsx3v/G7/xGx/96EeT"
	@"JAmTvatLOsVjH/RV/t2/+3cboEGK1wOd2YpP6yaVCy82Go0NQJmbP1qt1ppDZKttVnAA54Nmp1tWPtTHfuEXfuEXfuEXAsgymPVu"
	@"jYFuiRUiarfb//bf/tvw5rOo/7xk96JI+K699toPfehD3RdlTUceLsonPvGJVqtV+KrL1ly8xs6dX1ZK2zteY5lsger5lV/5lY99"
	@"7GPB+q8O/LsLFKH9+/u///t//dd/vRkLFRxAN1XRis8MP7Tb7cBd8QpdWiAy20wdqaAwOn87HLKlX/zFX/zVX/3V7lV1/7BCB81a"
	@"+4lPfOLLX/5y6NCep7wk/Pmxj31seHi4KEmtWfwJ//rggw+GbC8saT2S6t7RO3rHxW73C+tfyML8+q//ekHVubG4fGCpfPb/396X"
	@"B9lRXXefc2/3m10zGu2LJYQwi4zZLINjsrA5MXZMsBFfCpcJOEZ24lSJYByoMkkISeykjF1xgrGBmBSx85U+sPks85kYCDZgwInB"
	@"gEBYLNoGMdpHo9Esb97r7nvP98d579LqftvMvNHMmzm/oorRzHvdt2/f+zvrPef11xcvXuwqfZa7Ef/pxz/+MV88Xvw53pGcr/nM"
	@"M89MpK6ku92KFSv279/PVbJdO5eShTy/9rWvQb1r2TuZyscFAOBv/uZv4o/vhpRuyM6jeuWVV+bOnZuuKV3HEbIVcuKJJ+7bty9e"
	@"l7vke8/lcsaYq666CooFtCdjVPUyuQRjhddw/CVmygTZH4pe3SiKmpub77rrrmuuuSaXy1XmX+epGBoa+uxnP7t///7Kx6ASbyq+"
	@"RRPdJRNjm4j6D6WizYljwOlqLXWfXo6vAsDXv/71L3zhC/l8Pt66PSGJXUYQ13f6/Oc/z/WFJjXThojWr1+/ePHifD4ft/kSHzPG"
	@"NDU1PfPMM5s2bZo+R39LVicUAVDj+kxMXYMJAGH/ib9+1vqjKJozZ873vve9yy67bHR01LFAyUl2JSJ839+wYcPPf/5zV0656hup"
	@"kcgmrsS5DPpyF0xEp+tLZy60y+zf2tp6xx13/PEf/zGzPxN9hRrL7Fe54YYb2BKavP667MZZuXLlNddcUzL1Mz2ld911F6+Q6dz1"
	@"V5hhfFPkTQbFTB/5JkiTFLP//PnzH3jggQsvvDAMQ+4EWY4InIqayWS+9KUv3XfffbUog+5PiZyckqIFyvTnGiu18SDjzbnSQ3JC"
	@"yxUxreMG49NeCxYsuPfeez/2sY9xwWQXOU88tRsJK9p/9Vd/de+999YuWSeCz372s0uWLOH29BUkt+d5mzdv5hY9kxSQGAd9j+nD"
	@"4jMQCN7ZDLzhV61a9Ytf/CLeoivukk6008rn89lsloj+8R//EYpZ7RBryliBkQHg7rvvjjcuTvdqZ9/35s2b29raJuKTYRfW2rVr"
	@"h4aGSvYyc/53jjbffPPNMOEYQHwG+FKnnXYaN1Njv38YhvHml4nH534+bm7jTR0mSf1HxBUrVvT29vLA0q3ZEvGeT3/601A8WCc7"
	@"SCBoYPZnhjr//PPfeOMNIsrlcgkuThNBEAS5XI6IvvKVr0Cq+XtlUmCl/vbbb49LmkTnMuZlIurp6anlaG7V211wwQX8XBU6WTK1"
	@"/dmf/dnELQ83D3ydiy66qLe3N9GouST78+9Z+PHRaxeTn6SQphvkbbfdxl1/0zLSjZnbDb344osdHR3TPMQqkmmsmopgdr14iOXt"
	@"ffKTn+zr6+NOYekMmQQdhGHIXHnrrbfC2JP/WN7cfPPNLADSfWXjPwwMDJx66qkw3sR8J96uuOIK1qwrCAC2AP7wD/9w3AIgUWyO"
	@"x3zVVVcNDAzE86nSqTWueadj/y9/+ctxu2ryNj9r8cuXL9+9ezdbHuk37uaNp+i66647Dur/xGM/ss0FgrIy35HLDTfcwGe+uPF3"
	@"EAQl+33H1eQgCG644QYonmka02ZjRr722muttQkLIN28PoqiCy64wBkZ4ygExLe7/vrrediVLQBjzMUXXzwRAeDMDmZ/lnOczZng"
	@"+rQAYPINw/ALX/hC/CKTtwyc+v93f/d3bPyVnBnXTNRa+/LLL3d2djrJManySQSAWCXy7icFLnf7H/7hH9gzzlpeEATsm7YpcPY3"
	@"EQ0PD3/qU59yDDVW7wTf+tJLL3Xsnw4wsAzgzoJ/9Ed/BBNwyvMXv/GNbyQ8MGkl11o7NDR0xhlnjG8JxdsD8D/5pjyfrNonDj3E"
	@"n5fnNpvNXnvtteOTrGMFDxURlyxZ8vbbb8elVFoDcCcSPve5z6WdfrPHBTQzuGVae37ELTXZ08ucOG/evI0bNzq9OCoiHQZktmLz"
	@"f8+ePRdddBEA+L4fP5Q0VgFw5plnHj161Hn80xYAi6V4IHR8O5BJ+eGHH3YXTPia4jHn7du3c5nSsare7ogWj7O7u/uBBx5gnZr9"
	@"5nFfSro9A4fTd+3a5eY23hVgUv0/UPT+x4/IpQfJU/fKK6/MmTMnLvWn28mvyb6IsJOgscEMtWrVqmeffZaDfumUmHSOCrP/r3/9"
	@"a1aQM5mM83GPde/xJxcsWLBr1y5W8xN+/8Qh2E2bNo2bDd29du7c6drjxGWAuzUT3E9/+tN4wbux8il/913vetdTTz3lAqqJwIM7"
	@"U+0GwLr/r371qzVr1kCsZvVkO1j4RsuWLevt7S152Dvt+uMIefx0yHRTHCc+sMoXmWECYELPMiUTIRJ43DOmlOJ0z/e///3bt2/n"
	@"sGRJCnbWALMwM9Rjjz22dOlSx/4TeRGc1PjYY4+xVp7g4oQAeP3117l29Dgc4sxxF110EcuzRIu0+E2Z4O68806oLQCQ7ivAkvW8"
	@"88577bXX4glOJV3qLuGHX8HDDz/MyU71LUFRefy8GP76r/+6XHQknvxjjNmyZUt3d/c03ID1HdIMFgB1HrwIgAZ660opJpfLLrvs"
	@"4MGDLgOnQiYiK6fMUHfddVdra2vCOzHB3PyvfvWr7CJ3Hv+024FjEpdeeulYFU9X1wiKKaf8ROWym1jYrF+/vsYbJRJ+WGYk5rZc"
	@"w0gnZTnIceedd7LpcDzT6vkNLlu2jL3/JfOjEjbKn/7pn0I9juZNfwEwg/lHyHM2wkUmr7vuutHRUZd+U1IAuGTEkZGRIAiCIPiL"
	@"v/gLZ0BMnP0dL3/84x93FkAiGOAImsXPv//7v8Ox/bxq57j58+fz+YZ4ZDtNdkQ0MjJy1llnQc3Jl+6sMs/t+vXrebTsTC93IyfY"
	@"+JFvueWWuD5+3MC345p05UbL74X/+vrrr7P6L/U+BbPGxpkp7M8/fOlLX3Iu/nL5iO43Q0NDYRju27dv3bp1UEz2d8bEuOc5niC/"
	@"bNmynp6ekgQUF0XGmGw2u3bt2rEaAcxxn/nMZ1yaU4W7ENHzzz/P3q2xSjIA+Nu//Vv2WcUz+kveLooiVqgPHz7M1TQTNT6PwwJm"
	@"Ubp06dKenh4eti0Flos8OTfeeOP0VP9FzxUKLTv62bkO4qUlecf6vn/HHXewchr3hJSz+lk/3bJly7nnngvFw6jjpqfEG4nLgPvu"
	@"u89lZ5bzR7Fz5sEHH2TCrWqhx5+9s7Pz1VdfdRxXzhfPz/v3f//3zj1V2QvsaBQAWlpa7rnnnnht57joSj8UWwk7duz44Ac/CKXO"
	@"NxwfAQAAf/mXf5mwVxxcmITZf+fOnQsXLnRKgFBYZXnT6D4iEZ+NrackHNNdXV3333+/S/hJu0ESbMVs+Pjjj3NYskIdzRqHUfJb"
	@"zLOf+MQnwjCscB443iSADwQkStTFOxk4VVopxV71r3/96wnvf0kXBxsZ559/vpN2FR6HeZDHv2DBgoceesixfzmx6mr989w+8cQT"
	@"K1eudM9S4V7pB0z8c3zmFyIuXLiQs7AScisx+TzgeH0kYYcZzJ7C/jNkup134oQTTuD6bpyQHt/q6VQ/lyrzne98hzsjxk1+rAbn"
	@"cSrJWWnHFCJ2dHS8/PLLJf1RiZiEtfbw4cOsNfu+H48HJNRnrTU/+2c+8xknP0rWt4kruY8//nhTU1MFQyf+UOxcWrly5XPPPZeo"
	@"nlQu54cza4nou9/9bldXV1ySlbSQasFE1IIbb7zRWYTxDjlptaCnp2fRokUubVS2rTCSYLq/Rd7k55xzDqckZrNZUw1MT2EYfvGL"
	@"X+SgMR/14iCn53lMu57ncXFK3/f5N+pY6CLih0UrGAHMRC4UnK6S5siIj6FxqQb+uu/7bjxaa1fzGQD+5E/+xFFbotdYQrrwg/PZ"
	@"5qpKrkulPfvss7ds2RL3X1VO+OFHu/XWW3nGMplMeroYbmLLzS0/70RkwPz587du3epEfrnqpDwz7BmLy3XZYg3qG2g8KSSrbRxg"
	@"Frvwwgv37t2bqLhZjp4YPT09nHBZ0tXr6hwwMbkf0i/O/bKyy5j/umjRop07dzqWrKBHszticHDwtttuW7JkSbnLnn322d/97nfT"
	@"sqSkDGD6fu655+LlLUuq2PG80g9/+MPcYDKbzVZmf5dE39vbe+WVV0KpMJWbWGb/TCZTUteOO3AmqBn8+Z//efzoLxeAKpkJun//"
	@"/lWrVrl6f7Ot/OdUPe+Un7LGKX+RiTYdM0y2T9JDuYuvW7fuO9/5TmdnZxiGzo1ToUMet6zatm3bc88919nZaYxxG75kB0fuIJZo"
	@"sB4n0CAINm7c+P3vf5+bXqXfI/8mk8kEQfDFL37x9ttvN8bwUNNN2/nDDKbg3bt3b9q06emnn969e3c2m0XE7u7uk08++eKLL/7I"
	@"Rz7S0dERRZELNbt25/Fh8MC4ndlVV111//33c3MrbiBTcsD8lU996lPf/va329vbc7lcPGuo3Iq11nqet3379pdeeqm7u5tFjptD"
	@"OLZvJV/NhWET1M8z4Pv+I4888i//8i/xxmG1QGttre3u7n766adPOeUU95glVXuema9+9as333yz53ks5KZze6XJ4Iqp4p/xtcQR"
	@"zGpry6mH69evZ99u1Qr4iXgA1RX79+/nk8PllFYOpTJ3v/LKK5WLtcWNGHZNMAYHBw8fPnz48GHOrmG4c63lapryw46OjvIpXOfL"
	@"qqB2sXD6/Oc/76rmldP9S/6yvnMbBAEfWajRLx8/CbhhwwYXEyo3z2wW7Nu376STThqr939qteZpzi2N4mT3ps8MTrYMTGi4DSpy"
	@"nX7q+/7VV1/t+34QBJlMpkLf8zSYp1j9LGmNllRMSk4aR0rb29uh2G82fTu+kda6v7//pptu4g7j5Z4rbsRwb3QebXNzc3t7O7cm"
	@"DoIgXo8zbfQ4hZc/z7e+5ZZb2E5KWx6JyWlpabnhhhu4uy+TackHLzktLBji9o2TN+VuGn93kOpr393dPSYlkadx7ty5XM6z6krI"
	@"ZDL/9m//tn37drYbat8XU7iDpuHmTbzfRqEXDwSNacQwOSbcHbXsmXJdastxUAUBwM4NjiKWdOnEv8hel0ceeeSf//mfb7rppjAM"
	@"2SxIyJj09Z1gsNa6MGliwOVmgJV03/dvueWWzZs3+77PEYjK27itrY1vUZm107PEH06IpXIx1fRkJrxD7jHHBKVUGIZXX331mjVr"
	@"oiiqcPCYpfLevXv/9V//VVpqzzCBVOtqmZ0z2KAvLD5sz/NaW1udyzjuta+Xxeou5SprlqN4J0tKSo44WXued+utt/7kJz9hLq5K"
	@"iHFaTMcn41It/RSc7OT7/t1333333Xdzv/UKvgv3dU40Sodw08+VGHM8iJoO5CbcO+VesVPDx7pK+aZRFMXV/woXsdZqrf/jP/6j"
	@"p6fHhXCEbRtdRxzTS5RyH40qA1ymCquKY7rCmMx855ZJuHTGMXJGLpe77rrrXnjhBd/3uVhCSQdLXLtnJnW0WNXW5s+EYdjU1LRp"
	@"06Ybb7wxLh3LmSnlPDwVpFqF31cdZwVJMA7qd3YhEX3iE59g9T8dlYnPqta6r6/vnnvugUnOWRDU0fSfmRaASOlxyIB4OkplvRJS"
	@"PuuERyjBdyU/UC570rloahEtrHXu3bt33bp1v/zlL5ubm/l4cIIQEwOohUnjw+Y4QVNT0wMPPPDJT36S04dchLaqXhkvhVYyOQqO"
	@"TZSq8GoqCML03k5MbNV3mv6itba1tfVzn/uc67NWbiWweNi4ceOOHTvYjzd7WG9St2djGT1qlszgdHud436jCRZOkw6USS4uR0lu"
	@"MBXemnP+xD+ZZrEa01Q4xbOnp+fyyy//4Q9/2NLSwuyc4L6q3qREZNX9YIzxPK+lpeWOO+649tprc7mcY/9xU08tHra4HywtKkrG"
	@"Vyo4o8bEg/yC+DEvv/zytWvXsvc/PYZ4lm1/f/+3v/3teBKtuHomuD0bjlvEAmhUcA5fScFQef+UPGSUzoWvZXM6TqxR3jv2YY7e"
	@"v3//unXrbrnlllwuxw56TupP3KJqbpJTfjkW7XnegQMHrrnmmg0bNuRyOU5uqWWEbvPwsakKVJ5+8HJnoauejyv3zzEpUm4GWlpa"
	@"rr/++qplJ9j/s3Hjxtdee41PRYAcxpyVkCygxpYBLukwoYaXDKhCyrce/yERSEi4y/mvLjWFuS9x6zG5EdgFQURf+cpXnnzyydtu"
	@"u+2SSy4BAJdQFA+oprM848osF4Fobm7WWgdB8OCDD956663btm1jUTeO2CbfmnP8K/jQoVQUOj7UcsH5kqGIkp4uZupa7BXOwf34"
	@"xz++du3aIAg4SSyeDhs3FwDgyJEj3/rWtxLvVPaUQFxA031u+bSO7/tPPvkkTQPs3r170aJFUFsrx7TKzKFsrfWVV1756KOPurCw"
	@"I/ewCD71ls/n8/k8/ybumzpw4MB99913wQUXFFSbcfVc5FF1dXVxb+EphzHmvPPOg2oF+tl6yGQyL7zwQo1X/uY3vwnF82UNUfxZ"
	@"MCl8Mnk8JQrFJM2qs/cvvPDCm266qb29nc86uRP/TkOPvwj3S7fV2YBw+mPifGz683GVlr/LOSd33XUXl4IYd/KiO9OglHrf+973"
	@"0Y9+9OKLLz755JMXLlxY+bujo6N79ux58cUXf/aznz366KM9PT0A4Ps+K+/jm2TW/a+44ooNGzawpZJ2pLi8WEfN8Wl3JxUShhd/"
	@"0p1pSEyvmz33m+bm5h/84Af/9E//VCEBNy63tNY33XTTxz72MT4ZHrei4qmlmUxmy5Ytt91226FDhxKxHNn7IgAEDSAD4j8w35UM"
	@"CJc8LeUoLOGxiQuAkm6T+Ncdv/B1WPwkPEu1a9zO1+FY2/O81atXn3jiiatXr168ePG8efM6OjqampoAIJfL9fX1HTx48K233tq5"
	@"c+eOHTsOHToUd92MKd5bzn7lGWBh4I4lx09m8REz/pkFoZOm8bBq/BWkKwKV87k5KcvDqCpc42IpfnQuPZLEqCajqA7MvnTSySvp"
	@"M9nSVARAAwuA+BGwdE5Ogn3SLvvKFQgqrOn01+PyYBzrtWSySu0qvOd58fzRCWq1Jckajk06SqeoJkrLlYtXV93ecZrmVxyfhwoH"
	@"rd2S4LecSGN1oiv+z/Gd5xABUGEB1/3ZG08AyImSyV5njmrLfaxkxmfVWjTlSApKpbs4BTNBhXVZr+lkm3SBz/ifSqbVTzDR1s1h"
	@"QmomJqSCSl5uhtMOvcRv4jVNa6GVePA/bQumi23Es/4nY5/OJBdQjWwmRT2T+0fI+ngqHcf/vuNOWBzHKqolsbK+vSXK5eyPuzHL"
	@"+D45vsKcVXspy/acjDfYoNDyjgWCqdUfp1aiC+SlCAQCgUAgEAgEAoHYSvLUs+1tygsVzCroeu2cWcv+QhmlpgYAUQEgACECumwz"
	@"BFQIhFj4DGBxCdYc7wSFvHAVAIIiQEDi62hAKty2cHEEBPQAAYAqvEjOjgFAAA1ooTB04HvxVTQgAYDiWwIBAmgNgOARAihCQgRU"
	@"xcdHQBV/Kv4lFtMzucgFKF5Amj+p3SMBYeHv73zZTZKsOJHcdZofqQU0ftQr63HGkT8S8x+iBghBAVhEUIQEGhARI0sWQREhoIlR"
	@"swKoVE1IIQJpIiQyiFSkYAWKSEWKAC0ScoKstURQuClZqvIieYtoQANaIVkAJEQ0FgAIiEO5AICKRQw/HBICAFiMUbJS4PL2NYCJ"
	@"FfcpCiYmd74CELJEIQJCi0V9wgISEBICUkGKAgARiyVZcYL6qWp1U/+FCo+DwTHN5xkBEZQFKk/lrJYrDzxDZCECtAAApBAUQVRB"
	@"TVcECL5FtBSUWMgKwBx7H4VASNVK1CkEiwjHSAml0VcUWrAIYAqUDUAeaA0UgTUxvV4pUEQRgCJSGiKLQIBACMoWpwEVAAFR0XAx"
	@"qFEhmJDYlnAb0RbetYeKLCBAhEBAiiwhkAK0iAT2uAgBOdMz41EHC6D2asCCmW8VFaif5r132ZwlcyiKrAJCRWTBWLIUjAZH9h2M"
	@"DgRhYFB7wAaABiAkW0VNtwAAESG0LO+Yf9LCMAqQSGuFvkLUiIqQKLIUocrh3q1vm+EQwAMkIFPZtgCCtuWd3avmhiYA7Q32HMm/"
	@"PUqogcgAEhIgAYEGsMboeU2L1iy2XtTkZbL92YNb9kLIp5+KMoGNE6CCvs+eJbAIRArQAgIhEpkQ2mDBaYs6V8/3F8z1tG/zQb7v"
	@"6JFtfYe37w9HTAtqW9D5+dydqP+C6ScApkQGzELfS6M8LyIQwgm/e9aKS04eDQatry1oRKMjowwAmWAgd3hH31s/3dr//N6CZ9ww"
	@"vWNlPR0BUGFkbOcpC89Yf/Eh26fRNinf9zxEBQpJk40iMM1tRzP7v/x/7FBeoYnYKUUVR2xp4ftWvee6swdyR/ymtpFX+p67/VEc"
	@"1KQ8IACI0AIiWG3J2Hd9+Mw1V503EBye39Y1+MsDB3+9CYksu3icIUEFacheLSoweEEcGATS0fxzV5xyxTkd7+40rSoEhQhNllQE"
	@"kIeBHYff3PR837N7tVKKlGH3kS2IWJIlN22M8kafIq9x14r436erEQAAkIPhw9Q/QkeAvIzfaZXBjNGoTBToJtu5bOkHzly2+79e"
	@"f/X7z8OAVYgAZIkAkQvWpC9r2QdvNYANTDhIw0NelpRt9VvRV4pCH4k0kQcK/ExIpC0AqILiX71TZqiiIzo76GebbDD/9PlLf+vE"
	@"vT/eiR6QBbSogQiQLLWsaD3xgtX96lDWH8oADtKQ8+xz1IGKjiEEAkIEUkAWiEABakRDANREJ1+59t2XrR2YM3ogGs6QzjS1G2sj"
	@"ZUIVBCroOLvrN0+9bMvGZ3f8YIuKAJE9QIBAFis/kEB0sqkQAAJBkVMBACxaUMYH9Ech+3ofREYri36mfV6H153pyx0dzphll63x"
	@"53W8/K0nbNZqq7Sxpsp1VTF7RnmoPFJttinYPhhloUk1WyCrCIhQRSODQ3bIIoAFBLRQcKSUtS0sABJo8DzMZAhHvPDkD5956Lm3"
	@"o0Mhp/IQaItA2qz8yOn+8rYIjzRhRgFaj0A5xwwB2WK0l00AbcEoIM3qOyEgWt+evO7s1Ve+fy/ts3lapLqgN9/X2xsMjTa3+e3L"
	@"O1uWd/QHw1l/dM0151Mu2vmj1xRoAkUc4iDJAhLMegEgun9llXYq54cUKEOABhC9lnDv8IvfeIQOR0qhUqplfvuC80884dI1Q+2j"
	@"+23fkt8+8d37B97437+yoBAqm3QEaJkESVGkLCqvNWre+v2nBl8aAI91fXbWI1qEkEBhMXRQaTYUK+1aa+X76JPCIQznr+pa9Xtr"
	@"3vzey5qQy++RjTrWdC/7nTVHVM6QRwAhZizPNieigo2HkomLswEhFdJKESCydu5Zi065/Ny9cBBVtGC0Y9f/e3HPEzuzB0cgAFCQ"
	@"mZdZ8QfvXfH7Zw5kBvrU0dOv+mDfm/uHXh1A9AhccKGyS0sMaNnstUJN8N4zZhIF9dL+FQFYUMZaslYhoq+GELJoRzAawaG3Bnd+"
	@"76Utd/+8LWgBrQai/lUXvbdleQcZQ1VfBAEoCwDWs+ABKbJK69BTVnuhr/JajSrMKp0FzFmwLAwIq2gSYNAHAAVGk222oAg8wqzO"
	@"Lbv4lOYTWq0lUJrAQDOd8nvvVd1oonyGlLag0Cpir75iB7+G2IkHACgKHwNoAS0YyMC7P3T2UFsuMKNzqWvn/3152/e2ZN8eUZGn"
	@"lOdbPzwYbr/3hd4fvjgfOvJBNrcAT7jkdNLEuUhQOAIhx3dmOKcft1epJjLKGV8qr0FtoynW7BBAAYEBG1gbEIRKKw2oNGgkj7TO"
	@"+IeeenvvE9vmZuaGQai6vAVrlhMC1bCOkDQA+FZlCC3YPFDehDY0UZS3JrRkiKwBsnzYzKJCD8BLr/NjeuQW/h8ZFeW1RYXNystF"
	@"w7RArfrQe0gDAZK1XWcsnPsb7xrK92XQIlmNoYY8EOviqnBkLCGu2C0EaFGBh5Zs25L2OacsHDZDXV7rwNb+nT/eqsHTyrdgLEQh"
	@"GlSesvrNhzZn3+xra24dCoYWvWe51+0T50ihOP8F08AFNIUUU/d0+MoNTwRjm0z2/iOgAo8ALSjMgLZWkSLQ1hKhsYiAbz+zbeVv"
	@"r/Gbm0abos4V3YBQ7SAYAiC7gKxCQu2RBi9acsmp8J4RAiRDkQkjBd6IPvjsrrB/1KK2RBrQQjLFNPZyOUkUrFWRVeDpaCDXd+jo"
	@"glWLR83o4gtP2fXMttxrR7FTnfYH52ZbQ7Te6FsjeRN0nTo/MGQLJ70iDlwXTwxQ7NiX4tRYJCSAtkUdutOLwDZR687/2QxDoJUO"
	@"yAByGpS1QL5W9ij0bdm37LT5OTPkzWnzF7VEh0LOVkocWBDMPAVukj5cktYkBiCYBBPAEoAH6CkEAgNKkfatiZCIXx2iGj04mO8b"
	@"wpW+xbzXogrB2urypaizo1IAecgt/J0TmzUqq6yJQsyHyp873DGy8/CR/lFURJYsYbXLWgAgDtYiaqN3/uzVpZctHulGMxdO+egZ"
	@"L2/7+dLzV3eevehIcLDV737tkRcWnb4cTvPB8GFmZnwq5v+wh56jwgpAFU47c/pOR7MCQAIKMegdBoAIgZ8diIMR1iKBhaNvDy4L"
	@"gCAyOmqZ0zoKg4UjayBLfwa6fSZIaDV+Pf0x1XCTdRxcHBNvKDirVzMpPgJlNVqtLCrmNgJlEAz/iwA8iDAkHWkTqQK7V+4BSarI"
	@"q2gJwRqIrGczChVqBcpDz1dNTZRpogx6igAACZBsVbeJYuY2SNZG5DW14fbcnie3dzR1jowOdK9d1vmhJUsvOfmoGurItI1uOXT0"
	@"f3rn+G1ojI5AVc7IQQtgkQrlfQAAUPmEmiwBHwoGQkKKNIAGAtJIHjt6MCBlgT9pCxNbOC2HDbKPBNNfafbGajIcf+HWWJJ81j57"
	@"7KkNc58la4m0NRBZZQwUCt4AF1Xz2lsy3S3DEFrVHA5HYEApZciUZ2lkoo6AgNASKV/7IfU/3xMeyivlG1CgSIOfC1tyh7IAQJZT"
	@"gGxNw1ZWWbIRRAHpnL/7P7cu+sAqvUyNtOdPuuY3vdZMSKOZqH3HQ5tpwHoZD6K8pz1EVcFcwWLSZqH+DwGGEVkiZUkbv7OpkNmv"
	@"AQwoYsmpmPA7utsQTd6EYCgYyYPLLYU6pAAJBMfPBSQJZ7NM0QBQgGgBLQGRDYnAFBIYwScElQkht3jNsuaOpn4zil7T0MHhqqqG"
	@"BWURFbMfWQSwFnxqe+lHT0UvD0GmWCaBChWB3unrW/XUlHXLFCiKbI60UqN9wVuPvHrqdWuHo8FMe2vOjHZD2/7/7jn0wl6VUYBA"
	@"nqaAlK5kAzjep+LhtuDQSC4fmYwCZbveu3jvU7vQgiVlsXDAqxBLboHO0+eHKkTl231RsH8YoPDUVLBZrKw0wcSh6m4kptthT4T9"
	@"G86jEn/Y2Sn2is+skJQy2jMKCBBRKwVKA2IU5TIntr37d8/MwkgHNnsD9uCO3oJqW/3iVLw2ACkdZVqpRSvPh2bP833lN6HX7Hla"
	@"e4AKQClAxYWhK12Uw7WaAFBRRpFFg4j7ntk1+uZgxvNyNARo7eFo+0OvQh7QookwT36IHsUqNKfvwp4w5ORYQgVqsHdgdO9Qi9c+"
	@"RMHS81fP++ByayJtlEcKlOLEUmOjBb+5ovWsRYM02q47D/16X3Q4BK0LeVKoGs5zW3UXz/J8wikkCjWTHmY2vMjpvkmKhQoQQYH2"
	@"QBkwkYosUqQMaRO22zm/sejc6z+sVjUPm2yXP+fIC2+NvHkENdqKs4dgFBlWpC0qC6hAaYzy0YiBKKRcFIWhDfMQ5SgyNgJFHigu"
	@"TVrNZ4IAoDgyoYg8UhqBwPZHu37yWjt1atU015vb8+Sbg1v7UaM1FiwgaWOBqBjwxRJXpcJZZCiIN43maNT79JvzTJchL9duzrnu"
	@"dxb97gmmKYrYYWZDagkX/t6KM68+L9uSB5VpOZrZ+dTrECHG+wHI9hE0kAtI1sRsYf8i9Rc0XwV5HeEC77RPnwsjANr3m70581ta"
	@"TlsYtNDh/EB367z8tuwr9/8P5HWxmrOtQNIIRFistkMayQQ6d9LlZ9CRwFM+RRiRsQq0UX7ovfFfm4M9I4DeOxUUKnlqAMiyP5+0"
	@"JkICQq32/WLX0jXLl7xv9dHegd6fbEVCIlIKPQSwRuM7xTkLpSASFI2AVIxwA1kCrfCtJ15bfs5JCz+w7GBuLy5qOmfDhQfP7x3c"
	@"dsiO5HVHy7z3LO88de6IHqacXZCZ1/OTzcNb+5X2rTHWudiwwWoBVd3Fss2niwAQf72IwzoJAhtCkIVRv8ufd/Eqiog8nxQChMN2"
	@"xAv9pS0LR7b2P3/nU8GuLHrNENnKjm0L8c5iBimyaEczNPfCk3yNBNaQjaIIEJvJ68p1bN/yht0zDAiFamyV5GrBr46ayEJodSG5"
	@"nwhz+OLdT7cteCk/kjdHA24IQwoBLFBAyrNkAEAptIglithRzHNVCAYgHbXP3fPYB1s/svjMhQPBoYMq1/Qbi971geWayPoqR1F/"
	@"bqiNvBUwf9cjW9948FeKFJEFtIX8fxTvv2AyLYCplQEigRrdSgHwAMJm3TY3M7dJNSll0RIpayFEyHi2NRNQsC/b89+bX//Pl+xB"
	@"6yFaE4GyQJUPAihXCiKjvbaWtsAGng8GEIwlIGOMIosaEICsKUYUDHcIq7qkmpub5s+Z6+WUtm1aZSIATWABbQDDe4YUgA+QRwsW"
	@"wEB7y1zsbDcRtTYFxwjmUseBbVEwKEAkhQqDvaNPf+1Hp/+vDyz/rdW2Sw9FURYCUHkvsk3Q2uLPDQ9kNz/87I6HXsWAi1mbtFAR"
	@"COovAKb8iG8jlpWOj3y2nyJGIjSAMPj8weYhL28CQlAKgCgylgLK9Y/07TlwdHdfeCDP02WJT8FWnTJS3HQFwb412v+jXTnKgQeE"
	@"SMZYC0TEfWHyhKE9ggdCzrOvTpmWAGDojYGjD+0JohyNHsYjuWILMAsKkDSBNW6Ahvr/u7d9f1doTHbXEQjRHQODYlA4Zg5Yd3rN"
	@"AiFYIgJAsz96+VvP7Hz810vOWjnvpCVeVxP6oHI26j+89819u194M+jJFnrBVOxoOeV94o6nxlb75pI2hTVOEU63AYkAaHT9XwGA"
	@"AmNrmTSCYzoiViJrBaARDZHVCLYY1lXlv4exv1eMAitAwmKFTe67wrmdFsG1X3Ru93TnSk4yIsJji05XizsrBcrwhZoBmrmFMMAI"
	@"QDiGZTmrmG5Mm0sKujSYAJiFa3RGCgANCoBIFbIr32FFW/gz8zVx9U9yHVSq0KbiposKiYg4GkCASMjnZvGdVJxCM66iH1+hqqxE"
	@"K9SAYMGgV+j+jhEgkCUEjDUaLgwUCanYnwww5uJxreNrc9UoAA9ZzlCh+TzPCCoEgqqtjGft/hJOr++GlfkV1HODskrNHbSOUc95"
	@"bblyyVRo1UjxlVhx6aECJLAFukfWz7kOJ4ElsO4oWEEv5sEQUaFPS7khK9esHQ2hSwtCRQhACQFQcPC4dKR4Ts7Y9g4qBJ4RhYiA"
	@"QGQVkCJrx3LQa4btWdHcjyemLAg8M16zuBpToEI/xCLrF9VjRFDE2nKsgfqYdJWCKFHINgA7XQpVkrkAadHOIAJUqpClD1VOA3Ol"
	@"ZWSbBVEVMvsJwAAlxRJbHEigAImIJlSbzVJhsJYIgd45CodjX4ECkVJ1sADG97R1nA4xQWaCEXBsGxYsioWiTLDHSoyaLYD4V975"
	@"hzp2IdtjtXWoWjwH49ckVZRaVPoDBa+W491q/caqQcd6x1B6WmrYZaIyyzzU0wIopSJRZUWjjpMu76/xbQB2wh8b2HVlHsoVZ64h"
	@"3ln8IB1L8bb4WywhJ2rooXKM6EGK36L0oi80rp94DA0BwMaepHAeoSA9jSwlwWRDyxSMQ9EQu3tsLIeTciE89gc89hOU/tXY7WEs"
	@"+28cgwVdy/0w9l8hDCFB4HEaAQIY/5IvNaeTpJWLyTazlxRV++VYl0sJWqSalzaN/Rkq11zAd0wEqmEGyl1BlXEBCcZHR+JDHhP9"
	@"ejIRgvqCSlQYtOACsWmVg1SMMCvFahPOnNihK3bLHJtSWvisoqpXLp4WwGLOarGMNMb8QpT0CFE6Qjy+6cJYgIRcgEQ4bBoq+DNJ"
	@"ZxUxKcajYOwW8STeGWfktpKdNZ1fh1gAAkFcH599dxZNUyAqtugpspYEAoFgcrlGyEsgEEwTKJmCqmRdR8oW9hcIZAcJZPkKJjSN"
	@"M2kmZVUIxAIQCAQCQeMIAMnxEkwJZknte9lcgmmxCmUt1stOn7xpnOCV5f02+tIS+TEbXmvdUf0cgKTxzuyN5J7OnaGXw/QCgUCU"
	@"jvE/V8PNQ3zAojmKRiIQCGYaOwhxCASCOOpTCmL610iaDZVHa+H34+bekV5pAtnCAoFYAAJBfRa2LOC6QxrCyKoVyHKaIQauYKyQ"
	@"aqCyZGfyzE+Jx2B2plFJ5yiB6C+zQgaIWSPLSdSdGbKijv8SmamSXMKeAsFx219yWqUukFpAk6X+NK5CNM3PPAsEAvEYyFNP1rCV"
	@"UnW5jqx8geyvaQ49mxfQZF88baJO/1Vbr+FNh8cUjhCIPBMer/7dSa3RNjvf6/R56jqKtBnwKutY21EIS9DYkjMuAGQ1iygSyMTO"
	@"NsyEIHCNyQCyXgUCgcjUOPSsmtxy8zsRG6LhrAcxd2TSRPGXuZ118zXlkytvVyArbTbPyTRUI+QcgEDIZaZBTkiVnJNxLN36rvZp"
	@"+F6kGJxA2F9mXjBL51wsgMZeoFOyRhtlY0y5xS2s3dDzMxsMKREAM39ZjyNSXe4rs8e3MN1e4rSd+QYVcjUOW5xpgka1DCZ4QoK/"
	@"m75IQ2z4hk7akYyj6S+u5AUJZAsJh4paLbMqEAhmvb0l8yBoRLmlZuRTCQQCwQwQ8JN9awkCCwRCT4JZulq0rEWBQPwDIvam7eTP"
	@"HF4VCSEQShUIpg/EBSSCSiAQCETVEggEArEABAKB6C6CCgtgZqwBLftEIBDIth3TnLhz8o0uljx5tTN1sU5VGZOpvbtAMBkouZ6P"
	@"5yKvZVuNYzwiAAQCwZTxmkyR2JICgUAgVCYQCASCaSkA4jJAgsACgRCBQCwAgawGeUDBzJV2shhmMCQILBA0kkg+nuFHCXUKxGoW"
	@"jVgwXZb6DK5LPGtp53iOM30vOQlc69IXGSCYcpacQpVcrAGBbGyBoIp6JUtF0EA8Jou17DSJyiMQNCK7TXznImJ9t/+UhHBqgbiA"
	@"BAKBQCAQCASCmW4hiQUgqNsCEggEspcFAoFAIBAIBAJBI+D/A4Y6zvmPAEGKAAAAAElFTkSuQmCC";


/// Decodes the embedded Demo Editor icon once and caches it (MRC: the
/// cached image is retained for the life of the process).
static UIImage *DemoEditorIconImage(void) {
	static UIImage *image = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSData *data = [[NSData alloc] initWithBase64EncodedString:DemoEditorIconBase64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
		if (data != nil) {
			image = [[UIImage imageWithData:data] retain];
			[data release];
		}
	});
	return image;
}

@implementation DemoEditorIconView

- (void)drawRect:(CGRect)rect {
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (ctx == NULL) {
		return;
	}
	CGFloat w = CGRectGetWidth(self.bounds);
	// Simple black disc with a thin green ring, matching the
	// chosen Demo Editor icon. The exact embedded image fills it.
	CGContextSetFillColorWithColor(ctx, [[UIColor blackColor] colorWithAlphaComponent:0.94].CGColor);
	CGContextFillEllipseInRect(ctx, self.bounds);
	UIImage *icon = DemoEditorIconImage();
	if (icon != nil) {
		[icon drawInRect:self.bounds];
	}
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0].CGColor);
	CGContextSetLineWidth(ctx, MAX(1.5, w * 0.035));
	CGContextStrokeEllipseInRect(ctx, CGRectInset(self.bounds, 1.0, 1.0));
}

@end

// MARK: - DemoEditorArrowButton (game-speed arrows, v2.30)

/// A small code-drawn triangle button (green #4DD0E1, same as the
/// floating button): no image asset, no emoji. pointUp YES draws the
/// triangle pointing up, NO pointing down.
@interface DemoEditorArrowButton : UIButton
@property (nonatomic, assign) BOOL pointUp;
@end

@implementation DemoEditorArrowButton

- (void)drawRect:(CGRect)rect {
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (ctx == NULL) {
		return;
	}
	UIColor *green = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	CGContextSetFillColorWithColor(ctx, [green CGColor]);
	CGFloat w = CGRectGetWidth(self.bounds);
	CGFloat h = CGRectGetHeight(self.bounds);
	CGFloat m = 4.0;
	CGContextMoveToPoint(ctx, w / 2, self.pointUp ? m : h - m);
	CGContextAddLineToPoint(ctx, m, self.pointUp ? h - m : m);
	CGContextAddLineToPoint(ctx, w - m, self.pointUp ? h - m : m);
	CGContextClosePath(ctx);
	CGContextFillPath(ctx);
}

@end

// MARK: - DemoEditorGameSpeed (v2.30)

// Game speed: the game runs faster by scaling the TIME it reads.
// One continuous virtual clock, shared by both interposed
// functions: t_virtual = t_base + (t_real - t_real_base) * factor.
// Every factor change rebases (t_base = the virtual time right
// now, t_real_base = the real time right now), so time never
// jumps forward or backward, and it stays monotonic while the
// factor stays > 0. At startup the factor is 1.0 and both bases
// are 0, so the formula returns the real time exactly — at 1x
// behaviour equals before.
//
// Scaled — this is what a CADisplayLink-driven game like Hill
// Climb Racing reads: mach_absolute_time, which CACurrentMediaTime,
// CFAbsoluteTimeGetCurrent (NSDate), the CADisplayLink timestamp
// and clock_gettime(CLOCK_MONOTONIC) are all built on; and
// gettimeofday, which cocos2d-x's delta-time path reads. The
// display link still fires at the real 60Hz; each frame the game
// sees a bigger dt, so it simulates more per frame.
// NOT scaled: time(), clock_gettime(CLOCK_REALTIME), and anything
// the game times against a server — those keep real speed. The
// editor's own timing is safe: the freeze loop sleeps with
// [NSThread sleepForTimeInterval:] (nanosleep, real time), and no
// editor code reads NSDate / CACurrentMediaTime / gettimeofday.
// While speed is on, the game's own timers and UIView animations
// also run faster, and any date the game reads runs fast — the
// price of the clock trick, stated here, not hidden.
//
// The real clock readings NEVER come from the interposed symbols
// themselves. v2.30 resolved them by name at load time, but
// dyld returns the INTERPOSED replacement for an interposed
// symbol — so the "real" pointer was the replacement itself, and
// the first call during libSystem init recursed until the stack
// overflowed and Hill Climb Racing crashed at launch (v2.32).
// There is no by-name resolution anywhere in this file any more. Real ticks
// come from mach_continuous_time(), called DIRECTLY (v2.32, corrected):
// it is a mach trap in libsystem_kernel (declared in
// <mach/mach_time.h>, already imported), NOT a libc wrapper — it
// does not call mach_absolute_time, does not go through libc at
// all, and is NOT in the interpose table, so no recursion path
// exists, not even through libc internals. That matters: the
// first v2.32 fix read ticks from a libc uptime call, but
// Apple's Libc implements that call ON TOP of
// mach_absolute_time — and __DATA,__interpose redirects
// EVERY call site process-wide, including libc's internal one —
// so the recursion stayed open and the game still could not
// launch. mach_continuous_time() has no such layer under it.
// It returns time in the SAME tick units as mach_absolute_time
// (same tick rate), so NO timebase conversion is needed: the
// virtual clock only ever uses DELTAS, and continuous-time
// deltas equal absolute-time deltas. Continuous time also counts
// time asleep; that only shifts the absolute offset, and the
// virtual clock rebases on every factor change, so continuity
// holds. Real wall time comes from clock_gettime(CLOCK_REALTIME),
// also not interposed: gettimeofday is built ON clock_gettime in
// modern libc, not the reverse, so this direction is safe. Both
// replacements are safe to call before the constructor has run,
// with only static-zero state (a statically-initialised mutex;
// no lazy init, no dispatch_once, no NSLog, no NSDate, no
// CACurrentMediaTime anywhere on their paths).
typedef uint64_t (*DemoEditorMachAbsoluteTimeFn)(void);
typedef int (*DemoEditorGettimeofdayFn)(struct timeval *, void *);

// Defence in depth (v2.32): these stay NULL forever — nothing
// assigns them now that by-name lookup is gone. If one ever did point at
// its own replacement, every read site treats it as NULL (see
// DemoEditorInitClock and DemoEditorRealTicks), so a bad pointer can
// never recurse.
static DemoEditorMachAbsoluteTimeFn kDemoEditorRealMachAbsoluteTime = NULL;
static DemoEditorGettimeofdayFn kDemoEditorRealGettimeofday = NULL;

// Forward declarations so the guard in DemoEditorInitClock can
// compare the pointers against the replacements below.
static uint64_t DemoEditor_mach_absolute_time(void);
static int DemoEditor_gettimeofday(struct timeval *tv, void *tz);

// The virtual clock's state. Guarded by the lock: factor changes
// happen on the main thread (arrow taps), reads happen on the
// game's threads, and a torn read would jump time.
static pthread_mutex_t kDemoEditorClockLock = PTHREAD_MUTEX_INITIALIZER;
static double kDemoEditorSpeedFactor = 1.0;
static uint64_t kDemoEditorTimeBase = 0;     // virtual ticks at the last rebase
static uint64_t kDemoEditorTimeRealBase = 0; // real ticks at the last rebase
static int64_t kDemoEditorWallBaseUs = 0;     // virtual wall microseconds at the last rebase
static int64_t kDemoEditorWallRealBaseUs = 0; // real wall microseconds at the last rebase

static void DemoEditorInitClock(void) {
	// v2.32: deliberately does NOTHING that can recurse. The
	// real clock readings come from mach_continuous_time() and
	// clock_gettime (see DemoEditorRealTicks / DemoEditorRealTimeval),
	// never from a resolved function pointer. This function only
	// enforces the recursion guard: a "real" pointer equal to its
	// own replacement is a self-call, so it is dropped to NULL
	// and the non-interposed path is used instead. Safe to call
	// before the constructor has run, and from any thread.
	if (kDemoEditorRealMachAbsoluteTime == (DemoEditorMachAbsoluteTimeFn)DemoEditor_mach_absolute_time) {
		kDemoEditorRealMachAbsoluteTime = NULL;
	}
	if (kDemoEditorRealGettimeofday == (DemoEditorGettimeofdayFn)DemoEditor_gettimeofday) {
		kDemoEditorRealGettimeofday = NULL;
	}
}

// The real mach_absolute_time, with NO by-name lookup and NO call through
// any interposed symbol (v2.32, corrected): mach_continuous_time()
// directly. It is a mach trap — it does not call
// mach_absolute_time, does not go through libc, and is not in
// the interpose table, so it cannot recurse, even when libc
// itself calls mach_absolute_time internally during early
// libSystem init (the libc-uptime path it replaced
// failed exactly there: Libc implements it on top of
// mach_absolute_time). Same tick units as mach_absolute_time,
// so the value is returned as-is, with NO timebase conversion
// and NO lock taken on this path. Works with only static-zero
// state, so it is safe before the constructor has run.
// The pointer branch is only the recursion guard's safety net:
// the pointers stay NULL, and a pointer equal to the replacement
// is never called.
static uint64_t DemoEditorRealTicks(void) {
	if (kDemoEditorRealMachAbsoluteTime != NULL && kDemoEditorRealMachAbsoluteTime != (DemoEditorMachAbsoluteTimeFn)DemoEditor_mach_absolute_time) {
		return kDemoEditorRealMachAbsoluteTime();
	}
	return mach_continuous_time();
}

// The real gettimeofday, with NO call through any interposed
// symbol (v2.32): clock_gettime(CLOCK_REALTIME) converted to a
// struct timeval. The tz argument is ignored — the realtime
// clock carries no timezone, same as the old fallback path.
// Returns 0 on success, -1 if the clock read fails.
static int DemoEditorRealTimeval(struct timeval *tv) {
	struct timespec ts;
	if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
		return -1;
	}
	tv->tv_sec = (time_t)ts.tv_sec;
	tv->tv_usec = (suseconds_t)(ts.tv_nsec / 1000);
	return 0;
}

// Current virtual time in mach ticks. Snapshot the state under
// the lock, then do the math outside it.
static uint64_t DemoEditorVirtualTicks(void) {
	pthread_mutex_lock(&kDemoEditorClockLock);
	double factor = kDemoEditorSpeedFactor;
	uint64_t base = kDemoEditorTimeBase;
	uint64_t realBase = kDemoEditorTimeRealBase;
	pthread_mutex_unlock(&kDemoEditorClockLock);
	uint64_t real = DemoEditorRealTicks();
	return (uint64_t)((double)base + ((double)real - (double)realBase) * factor);
}

// Current virtual wall time in microseconds since the epoch,
// from a real wall reading in the same units.
static int64_t DemoEditorVirtualWallUs(int64_t realUs) {
	pthread_mutex_lock(&kDemoEditorClockLock);
	double factor = kDemoEditorSpeedFactor;
	int64_t base = kDemoEditorWallBaseUs;
	int64_t realBase = kDemoEditorWallRealBaseUs;
	pthread_mutex_unlock(&kDemoEditorClockLock);
	return (int64_t)((double)base + ((double)realUs - (double)realBase) * factor);
}

static double DemoEditorSpeedFactor(void) {
	pthread_mutex_lock(&kDemoEditorClockLock);
	double factor = kDemoEditorSpeedFactor;
	pthread_mutex_unlock(&kDemoEditorClockLock);
	return factor;
}

// Change the factor, rebasing so virtual time is continuous:
// the new base is the virtual time right now, the new real base
// is the real time right now. Same factor: nothing to do. Only
// ever called from main-thread UI actions, so factor changes
// cannot race each other.
static void DemoEditorSetSpeedFactor(double factor) {
	if (factor < 1.0) {
		factor = 1.0;
	}
	if (factor > 5.0) {
		factor = 5.0;
	}
	// Capture the current virtual times BEFORE changing the
	// factor, so the rebase below is continuous.
	uint64_t virtualTicks = DemoEditorVirtualTicks();
	uint64_t realTicks = DemoEditorRealTicks();
	int64_t virtualUs;
	int64_t realUs;
	struct timeval realTv;
	if (DemoEditorRealTimeval(&realTv) == 0) {
		realUs = (int64_t)realTv.tv_sec * 1000000LL + (int64_t)realTv.tv_usec;
		virtualUs = DemoEditorVirtualWallUs(realUs);
	} else {
		// Realtime clock unreadable: keep the wall clock where
		// it is instead of rebasing it on a made-up reading.
		pthread_mutex_lock(&kDemoEditorClockLock);
		virtualUs = kDemoEditorWallBaseUs;
		realUs = kDemoEditorWallRealBaseUs;
		pthread_mutex_unlock(&kDemoEditorClockLock);
	}
	pthread_mutex_lock(&kDemoEditorClockLock);
	if (factor == kDemoEditorSpeedFactor) {
		pthread_mutex_unlock(&kDemoEditorClockLock);
		return;
	}
	kDemoEditorTimeBase = virtualTicks;
	kDemoEditorTimeRealBase = realTicks;
	kDemoEditorWallBaseUs = virtualUs;
	kDemoEditorWallRealBaseUs = realUs;
	kDemoEditorSpeedFactor = factor;
	pthread_mutex_unlock(&kDemoEditorClockLock);
}

static uint64_t DemoEditor_mach_absolute_time(void) {
	return DemoEditorVirtualTicks();
}

static int DemoEditor_gettimeofday(struct timeval *tv, void *tz) {
	(void)tz;
	// v2.32: the real reading is clock_gettime(CLOCK_REALTIME)
	// (DemoEditorRealTimeval) — never a gettimeofday function
	// pointer, so this cannot recurse. The pointer branch is
	// only the recursion guard's safety net: the pointer stays
	// NULL, and a pointer equal to this replacement is never
	// called.
	struct timeval realTv;
	if (kDemoEditorRealGettimeofday != NULL && kDemoEditorRealGettimeofday != (DemoEditorGettimeofdayFn)DemoEditor_gettimeofday) {
		int result = kDemoEditorRealGettimeofday(&realTv, tz);
		if (result != 0) {
			return result;
		}
	} else if (DemoEditorRealTimeval(&realTv) != 0) {
		return -1;
	}
	if (tv == NULL) {
		return 0;
	}
	int64_t realUs = (int64_t)realTv.tv_sec * 1000000LL + (int64_t)realTv.tv_usec;
	int64_t virtualUs = DemoEditorVirtualWallUs(realUs);
	tv->tv_sec = (time_t)(virtualUs / 1000000LL);
	tv->tv_usec = (suseconds_t)(virtualUs % 1000000LL);
	return 0;
}

// The interpose table: dyld redirects every external call to
// these two symbols to the replacements above — the game, the
// frameworks, everything linked against libSystem.
typedef struct DemoEditorInterpose {
	const void *replacement;
	const void *original;
} DemoEditorInterpose;

__attribute__((used)) static const DemoEditorInterpose kDemoEditorInterposers[] __attribute__((section("__DATA,__interpose"))) = {
	{ (const void *)DemoEditor_mach_absolute_time, (const void *)mach_absolute_time },
	{ (const void *)DemoEditor_gettimeofday, (const void *)gettimeofday },
};

// MARK: - DemoEditorOverlay (floating button + menu)

/// Owns the floating button window (the Demo Studio floating button) and the
/// menu panel. The menu is a plain subview of the game's own
/// view (v2.16): NOT a second window — opening it as its own
/// UIWindow (initWithWindowScene: + hidden = NO) crashed the
/// game on tap — and NOT a child view controller either: the
/// v2.15 containment version crashed the game on tap too, on a
/// 2.15-signed copy. The pill window is a
/// DemoEditorOverlayWindow, which refuses key-window
/// status, so tapping it can never steal the key window from
/// the game.
@interface DemoEditorOverlayWindow : UIWindow
@end

@implementation DemoEditorOverlayWindow

// The floating button must stay tappable without ever stealing
// key-window status from the game: a tap inside a visible
// non-key window can make that window key, and a game that
// loses its key window mid-frame can crash. Refusing key
// status is the standard way to keep an overlay window
// non-key (the status bar window does the same thing).
- (BOOL)canBecomeKeyWindow {
	return NO;
}

// The pill window grows taller than the pill itself while the
// speed arrows are visible. Only the floating button button, the arrows
// and the label are interactive: a touch anywhere else in the
// window must fall through to the game, or the taller window
// would swallow a strip of gameplay touches.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
	UIView *hit = [super hitTest:point withEvent:event];
	if (hit == self || hit == self.rootViewController.view) {
		return nil;
	}
	return hit;
}

@end

@interface DemoEditorOverlay : NSObject <UIGestureRecognizerDelegate>

+ (instancetype)shared;
- (void)setup;
- (void)showMenu;
- (void)hideMenu;
- (void)pillTapped;
- (void)dragged:(UIPanGestureRecognizer *)gesture;
- (void)speedLongPressed:(UILongPressGestureRecognizer *)gesture;
- (void)speedUpTapped;
- (void)speedDownTapped;
- (UIWindow *)keyWindow;
// v2.32 feature 7 (value watch): live on-screen value + alert
// on change. Declared here on the real interface — an earlier
// (DemoEditorWatch) category above the menu section was deleted in
// 2.33 because a category cannot be declared before the
// class's @interface exists (that failed the 2.32 build).
- (void)startWatchingResult:(DemoEditorResult *)result;
- (void)stopWatching;
- (BOOL)isWatchingResult:(DemoEditorResult *)result;
- (void)watchTick;

@end

@implementation DemoEditorOverlay {
	UIWindow *_pillWindow;
	DemoEditorMenuViewController *_menu;
	DemoEditorIconView *_iconView;
	UIButton *_pillTapButton;
	DemoEditorArrowButton *_speedUpButton;
	DemoEditorArrowButton *_speedDownButton;
	UILabel *_speedLabel;
	BOOL _speedArrowsVisible;
	NSUInteger _setupAttempts;
	BOOL _longPressFired;
	// v2.32 feature 7: the watched value, its label on screen,
	// the 1s timer that refreshes it, and the last value shown
	// (as DISPLAYED bits — what the player sees, transforms
	// undone — so the change alert compares what changed on
	// screen, not stored bits).
	DemoEditorResult *_watchResult;
	UILabel *_watchLabel;
	NSTimer *_watchTimer;
	uint64_t _watchLastDisplayedBits;
	BOOL _watchHasLastValue;
}

+ (instancetype)shared {
	static DemoEditorOverlay *shared = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		shared = [[DemoEditorOverlay alloc] init];
	});
	return shared;
}

- (UIWindowScene *)foregroundScene {
	for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
		if (scene.activationState != UISceneActivationStateForegroundActive) {
			continue;
		}
		if ([scene isKindOfClass:[UIWindowScene class]]) {
			return (UIWindowScene *)scene;
		}
	}
	return nil;
}

- (void)setup {
	if (_pillWindow != nil) {
		return;
	}
	// The dylib constructor can run before SwiftUI connects its
	// UIWindowScene. A window created then has no scene and never
	// appears, so wait and retry until the foreground scene exists.
	if ([self foregroundScene] == nil) {
		if (_setupAttempts < 40) {
			_setupAttempts += 1;
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
			               dispatch_get_main_queue(), ^{
				[self setup];
			});
		}
		return;
	}

	// The floating button: the Demo Editor app icon itself
	// (DemoEditorIconView) — the art is embedded as
	// base64 in this file, no asset catalog needed.
	// A clear button on top takes the tap; the pan gesture on the
	// window takes the drag. The button is a 52pt circle.
	UIViewController *host = [[UIViewController alloc] init];
	host.view.backgroundColor = [UIColor clearColor];

	_iconView = [[DemoEditorIconView alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
	_iconView.backgroundColor = [UIColor clearColor];
	[host.view addSubview:_iconView];

	_pillTapButton = [UIButton buttonWithType:UIButtonTypeCustom];
	_pillTapButton.frame = CGRectMake(0, 0, 52, 52);
	_pillTapButton.backgroundColor = [UIColor clearColor];
	[_pillTapButton addTarget:self action:@selector(pillTapped) forControlEvents:UIControlEventTouchUpInside];
	[host.view addSubview:_pillTapButton];

	// Game speed (v2.30): the two arrows and the factor label sit
	// above / below the pill inside the same window, so they follow
	// it when it is dragged or snapped. Hidden until a long-press
	// turns speed on.
	_speedUpButton = [[DemoEditorArrowButton alloc] initWithFrame:CGRectZero];
	_speedUpButton.pointUp = YES;
	_speedUpButton.backgroundColor = [UIColor clearColor];
	[_speedUpButton addTarget:self action:@selector(speedUpTapped) forControlEvents:UIControlEventTouchUpInside];
	_speedUpButton.hidden = YES;
	[host.view addSubview:_speedUpButton];

	_speedDownButton = [[DemoEditorArrowButton alloc] initWithFrame:CGRectZero];
	_speedDownButton.pointUp = NO;
	_speedDownButton.backgroundColor = [UIColor clearColor];
	[_speedDownButton addTarget:self action:@selector(speedDownTapped) forControlEvents:UIControlEventTouchUpInside];
	_speedDownButton.hidden = YES;
	[host.view addSubview:_speedDownButton];

	_speedLabel = [[UILabel alloc] initWithFrame:CGRectZero];
	_speedLabel.backgroundColor = [UIColor clearColor];
	_speedLabel.textColor = [UIColor whiteColor];
	_speedLabel.font = [UIFont boldSystemFontOfSize:11];
	_speedLabel.textAlignment = NSTextAlignmentCenter;
	_speedLabel.shadowColor = [UIColor blackColor];
	_speedLabel.shadowOffset = CGSizeMake(0, 1);
	_speedLabel.text = @"1x";
	_speedLabel.hidden = YES;
	[host.view addSubview:_speedLabel];
	[self layoutPillSubviews];

	UIWindowScene *scene = [self foregroundScene];
	if (scene != nil) {
		_pillWindow = [[DemoEditorOverlayWindow alloc] initWithWindowScene:scene];
	} else {
		_pillWindow = [[DemoEditorOverlayWindow alloc] initWithFrame:CGRectMake(16, 160, 52, 52)];
	}
	_pillWindow.frame = CGRectMake(16, 160, 52, 52);
	_pillWindow.windowLevel = UIWindowLevelStatusBar + 1;
	_pillWindow.backgroundColor = [UIColor clearColor];
	_pillWindow.rootViewController = host;
	_pillWindow.hidden = NO;

	UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc]
		initWithTarget:self action:@selector(dragged:)];
	drag.delegate = self;
	[_pillWindow addGestureRecognizer:drag];

	// Game speed (v2.30): hold the pill ~0.6s to turn speed on
	// (2x, arrows appear) or off again (1x, arrows hide). The
	// long-press fires while holding (state Began at 0.6s); if
	// the finger moves more than 10pt first, the long-press
	// fails and the drag takes over, so dragging the pill can
	// never turn speed on by accident.
	UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc]
		initWithTarget:self action:@selector(speedLongPressed:)];
	longPress.minimumPressDuration = 0.6;
	longPress.allowableMovement = 10.0;
	longPress.delegate = self;
	[_pillWindow addGestureRecognizer:longPress];
}

/// The game's key window, found the same way
/// the translation overlay finds it: the foreground scene's
/// window whose isKeyWindow is YES. Nil if the game has no
/// key window right now — showMenu bails out instead of
/// opening the menu anywhere else.
- (UIWindow *)keyWindow {
	for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
		if (scene.activationState != UISceneActivationStateForegroundActive) {
			continue;
		}
		if (![scene isKindOfClass:[UIWindowScene class]]) {
			continue;
		}
		for (UIWindow *window in ((UIWindowScene *)scene).windows) {
			if (window.isKeyWindow) {
				return window;
			}
		}
	}
	return nil;
}

- (void)showMenu {
	if (![NSThread isMainThread]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self showMenu];
		});
		return;
	}
	// Already open and on screen: nothing to do.
	if (_menu != nil && _menu.view.window != nil && !_menu.view.hidden) {
		return;
	}
	// Reopen after a close: the menu is still attached to the
	// game's window, just hidden. Drop any edit panel left
	// open from last time, so the menu reopens on the results
	// list, not on a stale row.
	if (_menu != nil && _menu.view.window != nil) {
		[_menu hideEditPanel];
		_menu.view.hidden = NO;
		// v2.32 feature 10: the live refresh runs only while
		// the menu is visible — restart it on every reopen.
		[_menu startLiveRefresh];
		return;
	}
	// First open, or the host view went away while the menu was
	// hidden (its screen dismissed): drop the stale menu and
	// rebuild it below.
	if (_menu != nil) {
		[_menu.view removeFromSuperview];
		_menu = nil;
	}
	// NO containment (v2.16): the menu used to open as a child
	// view controller of the game's topmost view controller
	// (v2.15), but tapping the pill still crashed the game on a
	// 2.15-signed copy — the same crash as the second-window
	// version before it. addChildViewController /
	// didMoveToParentViewController are the only steps that
	// invoke the foreign game view controller's own machinery,
	// and they are the last suspect left by elimination:
	// viewDidLoad is pure UIKit, keyWindow and the host walk
	// are pure reads, and addSubview is the same plain view op
	// ads and SDKs do inside games. So the menu is now a plain
	// subview of the game's view — no containment at all. The
	// The menu edits inline inside itself now (v2.26):
	// tapping a result row opens an edit panel that is a plain
	// subview of the menu — no UIAlertController anywhere,
	// because two alert generations (2.24, 2.25) both failed
	// on device with a dead, untypeable field. The game keeps
	// its key window, its scene and its runloop untouched.
	// No memory scan starts here: searching only starts when
	// the user taps بحث.
	UIWindow *keyWindow = [self keyWindow];
	if (keyWindow == nil) {
		return;
	}
	UIViewController *host = keyWindow.rootViewController;
	while (host.presentedViewController != nil) {
		host = host.presentedViewController;
	}
	if (host == nil) {
		return;
	}
	_menu = [[DemoEditorMenuViewController alloc] init];
	// v2.22: the menu used to be inset 60pt top/bottom, which left
	// the results table only ~14pt tall in landscape — the result
	// rows were invisible and untappable, so the editor could
	// search but never edit. 16pt insets give the table ~100pt
	// (2+ rows, scrollable) on an iPhone 11 landscape screen.
	_menu.view.frame = CGRectInset(host.view.bounds, 16, 16);
	_menu.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[host.view addSubview:_menu.view];
	// v2.32 feature 10: start the live refresh now that the
	// menu is on screen.
	[_menu startLiveRefresh];
}

- (void)hideMenu {
	// Dismiss the keyboard too if the value field was editing,
	// so it does not linger over the game after the menu closes.
	[_menu.view endEditing:YES];
	_menu.view.hidden = YES;
	// v2.32 feature 10: the menu is gone — stop the live
	// refresh timer (it would otherwise keep re-reading rows
	// the user cannot see). Watching (feature 7) is NOT
	// stopped here: its label lives outside the menu, on the
	// game itself, and keeps updating while the game runs.
	[_menu stopLiveRefresh];
}

// MARK: v2.32 feature 7 — value watch
//
// One value, watched live: a small label sits on the game
// itself (top centre, below the status bar), showing the
// value's current number, refreshed every second. The label
// and its container never take touches (userInteractionEnabled
// NO), so gameplay taps pass straight through it. When the
// value changes, the label says so plainly and flashes green
// for two seconds, then goes back to the plain value — the
// alert IS the label, no popup to dismiss mid-game. Watching
// survives the menu closing; only the edit panel's "إيقاف
// المراقبة" stops it. Cost: one vm_read a second.

- (BOOL)isWatchingResult:(DemoEditorResult *)result {
	return _watchResult != nil && result != nil && _watchResult == result;
}

- (void)startWatchingResult:(DemoEditorResult *)result {
	if (result == nil || result.address == 0) {
		return;
	}
	[self stopWatching];
	_watchResult = [result retain];
	_watchHasLastValue = NO;
	_watchLastDisplayedBits = 0;
	UIWindow *keyWindow = [self keyWindow];
	if (keyWindow == nil) {
		[_watchResult release];
		_watchResult = nil;
		return;
	}
	UIViewController *host = keyWindow.rootViewController;
	while (host.presentedViewController != nil) {
		host = host.presentedViewController;
	}
	if (host == nil) {
		[_watchResult release];
		_watchResult = nil;
		return;
	}
	CGRect bounds = [UIScreen mainScreen].bounds;
	CGFloat width = 260.0;
	_watchLabel = [[UILabel alloc] initWithFrame:CGRectMake((CGRectGetWidth(bounds) - width) / 2.0, 64.0, width, 30.0)];
	_watchLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.6];
	_watchLabel.textColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
	_watchLabel.font = [UIFont boldSystemFontOfSize:14];
	_watchLabel.textAlignment = NSTextAlignmentCenter;
	_watchLabel.layer.cornerRadius = 8;
	_watchLabel.clipsToBounds = YES;
	// Pass-through touches: the label never takes a touch, so
	// it can never block gameplay.
	_watchLabel.userInteractionEnabled = NO;
	_watchLabel.text = DemoLoc(@"مراقبة…");
	[host.view addSubview:_watchLabel];
	_watchTimer = [NSTimer scheduledTimerWithTimeInterval:kDemoEditorWatchInterval
												   target:self
												 selector:@selector(watchTick)
												 userInfo:nil
												  repeats:YES];
	[self watchTick];
}

- (void)stopWatching {
	[_watchTimer invalidate];
	_watchTimer = nil;
	[_watchLabel removeFromSuperview];
	[_watchLabel release];
	_watchLabel = nil;
	[_watchResult release];
	_watchResult = nil;
	_watchHasLastValue = NO;
}

- (void)watchTick {
	if (_watchResult == nil || _watchLabel == nil) {
		[self stopWatching];
		return;
	}
	DemoEditor *engine = [DemoEditor shared];
	uint64_t now = 0;
	BOOL readable = [engine readBitsAt:_watchResult.address type:_watchResult.type bitsOut:&now];
	if (!readable) {
		_watchLabel.text = DemoLoc(@"المراقبة: ؟");
		return;
	}
	uint64_t displayed = DemoEditorDisplayedBitsForStored(now, _watchResult.transform, _watchResult.transformParam, _watchResult.type);
	NSString *valueText = DemoEditorStringForBits(displayed, _watchResult.type);
	if (!_watchHasLastValue) {
		_watchHasLastValue = YES;
		_watchLastDisplayedBits = displayed;
		_watchLabel.text = [NSString stringWithFormat:DemoLoc(@"القيمة: %@"), valueText];
		return;
	}
	if (displayed != _watchLastDisplayedBits) {
		NSString *oldText = DemoEditorStringForBits(_watchLastDisplayedBits, _watchResult.type);
		_watchLastDisplayedBits = displayed;
		_watchLabel.text = [NSString stringWithFormat:DemoLoc(@"تغيّرت القيمة: %@ (كانت %@)"), valueText, oldText];
		// Flash green for two seconds, then back to the plain
		// value line — the alert is visible without stealing
		// a tap or covering the game.
		_watchLabel.backgroundColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
		_watchLabel.textColor = [UIColor blackColor];
		// Capture THIS label: if the user starts watching a
		// different value inside the two seconds, the delayed
		// block must not repaint the new label with the old
		// value.
		UILabel *flashedLabel = _watchLabel;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			if (_watchLabel != flashedLabel || _watchResult == nil) {
				return;
			}
			flashedLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.6];
			flashedLabel.textColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.25 alpha:1.0];
			flashedLabel.text = [NSString stringWithFormat:DemoLoc(@"القيمة: %@"), DemoEditorStringForBits(_watchLastDisplayedBits, _watchResult.type)];
		});
		return;
	}
	_watchLabel.text = [NSString stringWithFormat:DemoLoc(@"القيمة: %@"), valueText];
}

- (void)pillTapped {
	if (![NSThread isMainThread]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self pillTapped];
		});
		return;
	}
	// A long-press just fired on this same touch-up: it already
	// toggled speed, so this tap must not open the menu too.
	if (_longPressFired) {
		_longPressFired = NO;
		return;
	}
	if (_menu != nil && _menu.view.window != nil && !_menu.view.hidden) {
		[self hideMenu];
	} else {
		[self showMenu];
	}
}

- (void)dragged:(UIPanGestureRecognizer *)gesture {
	if (gesture.state == UIGestureRecognizerStateChanged) {
		CGPoint translation = [gesture translationInView:_pillWindow];
		CGPoint center = _pillWindow.center;
		center.x += translation.x;
		center.y += translation.y;
		_pillWindow.center = center;
		[gesture setTranslation:CGPointZero inView:_pillWindow];
		return;
	}
	if (gesture.state != UIGestureRecognizerStateEnded &&
		gesture.state != UIGestureRecognizerStateCancelled) {
		return;
	}
	// Drag ended: snap to the nearest left/right screen edge and
	// clamp inside the screen, so the button never sits in the
	// middle of the play area blocking gameplay.
	CGRect bounds = [UIScreen mainScreen].bounds;
	CGPoint center = _pillWindow.center;
	CGFloat halfW = CGRectGetWidth(_pillWindow.frame) / 2;
	CGFloat halfH = CGRectGetHeight(_pillWindow.frame) / 2;
	CGFloat margin = 8;
	CGFloat targetX = (center.x < CGRectGetMidX(bounds))
		? (halfW + margin)
		: (CGRectGetWidth(bounds) - halfW - margin);
	CGFloat targetY = MIN(MAX(center.y, halfH + margin),
						  CGRectGetHeight(bounds) - halfH - margin);
	[UIView animateWithDuration:0.2 animations:^{
		_pillWindow.center = CGPointMake(targetX, targetY);
	}];
}

// Game speed (v2.30): positions the floating button, the tap button, the
// arrows and the factor label inside the pill window. When the
// arrows are visible the pill sits 32pt down so the up arrow fits
// above it; hidden, the pill is back at the top of its 52pt window.
- (void)layoutPillSubviews {
	CGFloat top = _speedArrowsVisible ? 32.0 : 0.0;
	_iconView.frame = CGRectMake(0, top, 52, 52);
	_pillTapButton.frame = CGRectMake(0, top, 52, 52);
	_speedUpButton.frame = CGRectMake(14, 4, 24, 24);
	_speedLabel.frame = CGRectMake(0, top + 54, 52, 14);
	_speedDownButton.frame = CGRectMake(14, top + 70, 24, 24);
}

// Shows or hides the speed arrows + label, resizing the pill
// window around the pill's current centre so the pill itself does
// not move on screen, and clamping the taller window on screen.
- (void)setSpeedArrowsVisible:(BOOL)visible {
	_speedArrowsVisible = visible;
	_speedUpButton.hidden = !visible;
	_speedDownButton.hidden = !visible;
	_speedLabel.hidden = !visible;
	CGRect bounds = [UIScreen mainScreen].bounds;
	CGPoint center = _pillWindow.center;
	CGFloat height = visible ? 130.0 : 52.0;
	CGFloat halfH = height / 2.0;
	CGFloat y = MIN(MAX(center.y, halfH + 8.0), CGRectGetHeight(bounds) - halfH - 8.0);
	_pillWindow.frame = CGRectMake(CGRectGetMinX(_pillWindow.frame), y - halfH, 52.0, height);
	[self layoutPillSubviews];
}

- (void)updateSpeedLabel {
	_speedLabel.text = [NSString stringWithFormat:@"%.0fx", DemoEditorSpeedFactor()];
}

// Long-press on the pill: first press turns speed on at 2x and
// shows the arrows; a second press turns it off (1x) and hides
// them. Fires on release after holding >= 0.6s: the recognizer
// waits for the drag to fail first, and a still hold only fails
// the drag when the finger lifts — a drag itself never fires it.
// Sets the flag pillTapped checks, so the same touch-up does not
// also open the menu.
- (void)speedLongPressed:(UILongPressGestureRecognizer *)gesture {
	if (gesture.state != UIGestureRecognizerStateBegan) {
		return;
	}
	_longPressFired = YES;
	if (_speedArrowsVisible) {
		DemoEditorSetSpeedFactor(1.0);
		[self setSpeedArrowsVisible:NO];
	} else {
		DemoEditorSetSpeedFactor(2.0);
		[self setSpeedArrowsVisible:YES];
		[self updateSpeedLabel];
	}
}

- (void)speedUpTapped {
	double factor = DemoEditorSpeedFactor();
	if (factor >= 5.0) {
		return;
	}
	DemoEditorSetSpeedFactor(factor + 1.0);
	[self updateSpeedLabel];
}

// Down to 1x keeps the arrows visible: only a second long-press
// hides them.
- (void)speedDownTapped {
	double factor = DemoEditorSpeedFactor();
	if (factor <= 1.0) {
		return;
	}
	DemoEditorSetSpeedFactor(factor - 1.0);
	[self updateSpeedLabel];
}

// Arrow and label touches must not drag the pill or fire the
// long-press: they are buttons, not drag handles.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
	if (touch.view == _speedUpButton || touch.view == _speedDownButton || touch.view == _speedLabel) {
		return NO;
	}
	return YES;
}

@end

__attribute__((constructor)) static void DemoEditorInit(void) {
	// Game speed (v2.32, corrected): the clock needs no setup
	// any more — the real readings come from
	// mach_continuous_time() / clock_gettime, not from resolved
	// pointers — so this only enforces the recursion guard. The
	// replacements are safe even before this constructor runs.
	DemoEditorInitClock();
	dispatch_async(dispatch_get_main_queue(), ^{
		[[DemoEditor shared] setup];
		[[DemoEditorOverlay shared] setup];
	});
}
