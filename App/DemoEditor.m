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
	@"iVBORw0KGgoAAAANSUhEUgAAAgAAAAIACAYAAAD0eNT6AAD2qElEQVR4nOy9d5wcR5n//3mqemaztLsKVrCVbMs555xzIBkM"
	@"38NwByanL/E4fhx33MEXOB+HDzi4Ix13YAw24CgH2cJZzpYtyUGWLMmyslbaHGamu57fH9XVUz07MzuzO7s7u1tvv9ra7e1Q"
	@"01Nd9dQTiZnhcDgqi3mvlFLRz0QEIQSIaMjze3p60NHRgb1796KjowN79uzBrl27sHfv3mhfZ2cnurq60NXVhd7eXvT39yOT"
	@"ySCVSsH3fWQyGQRBAKUUiAhBEJR0b4OUEp7nQQiBRCKB2tpa1NXVob6+Ho2NjZg2bRqmT5+OlpYWNDU1oaWlBa2trZg1axZm"
	@"z56NlpYWNDc3o6WlBQ0NDUPezzwr87zsZ1VOux0OR2mQEwAcjpFhJi2zCSEghCh4fE9PD/bu3Ys9e/Zg586d2LZtG3bs2BFt"
	@"e/bsQXt7Ozo7O9Hd3Y2+vj4M8Z7m/aM9aZqfy33fSzg+78xMRGhoaEBTUxOmTZuGlpYWzJ41G/vN2Q/z58/H/Pnzsf/8/TFv"
	@"/rxIWKipqSl4kyAIwMwgotjmcDiGjxMAHI4C2O+GPYEyc7SqLrSiV0qhra0NW7ZswYYNG7BhwwasX78eGzZswK5du7Br1y70"
	@"9PQUvHXujmICRaE2V5p8q/F8goUtDOW7TO6OlpYWzJ49G/Pnz8dBBx2EpUuX4uCDD8bChQtxwAEHoLW1NW97zPdghC4nFDgc"
	@"5eEEAIejALZK2kwu+Sbirq4ubNmyBa+//jpWr16Nl19+GZs2bcKbb76JvXv35psIGUBsJSuEGDRp2r8P9Z5W68SXKzTkE6Ry"
	@"TzE/JJNJzJo1CwsXLsSCBQtw1FFH4cgjj8SBBx6IBQsWoKmpadD97Gs6TYHDURwnADimFPn6e+6kZCb8fJN9R0cHNm7ciDVr"
	@"1mD16tVYvXo11q9fjx07diCdTsduZX6QUua9x1Dtsts2nM813pTadnuSts8xan/7UEALBvvvvz+WLFmCww47DMcddxyOPvpo"
	@"HHjggWhubh50fXOdXC1Bsb7gcEwFnADgmFIUUlXns9v39/dj/evr8dzzz2Ht2rV46aWX8Prrr2P79u25K1cmIkgp817bvWOl"
	@"kTv52kKB/Tff92OHAVrImjt3Lg499FAcc8wxOP7443HcccdhyZIlg3wLlFKRCcdpCRxTGScAOKYMRj1sBn/P82J/b29vx+vr"
	@"Xsczzz6DJ598Es8//zw2btyYO+EwAHieByIqpsqO3dcxNOVoDMy/xnRivldzCADU1dVh8eLFOOaYY3Daaafh9NNPxxFHHIHa"
	@"2trY9WwNQam+Fg7HZMAJAI5Jjb0Kt1fogJ7w165di4cffhhPPvkkVq9ejW3btsVOB7IqfNvprJTJyr1blaEcwcCewHM1BVJK"
	@"HHjggTjmmGNw+umn48wzz8Shhx2KxobG6CBmjsIlSw3ZdDgmKk4AcEw67InaXuUrpfDaa69h5cqVeOCBB/DMM89g8+bNsVPt"
	@"ScSp8CcO+SbqXPV+PtPB0qVLceqpp+Kiiy7C6aefjiVLlsSuEQQBADhhwDEpcQKAY1Jgr8ztVeDevXvxwgsv4MEHH8RDDz2E"
	@"NWvWYGBgwPw5st3bQoNj4lFscra/U3siN5O7uURjYyOOP/54nHvuuTj//PNx3HHHYdq0adEBxszgTAWOyYITABwTFjMg2172"
	@"ALB161Y88sgjuOuuu/DYY49h+/bt9mnseV5JtnvH5KeAQEAAsGjRIpx99tm4/PLLcc4552DOnDnRecZU4IQBx0TGCQCOCYWZ"
	@"9HMd+N544w2sWLECd999N5544gns27fP/Cla5dsrfNfvHbkY7ZEQIkqhbP40a9YsnH766bjssstw4YUX4sADD4zOc8KAY6Li"
	@"BABH1VNogF2zZg3uv/9+3HPPPXjhhRfQ2dkZnWJWdrlq/eGmxHVMDXJNCaa/2dqBadOm4eSTT8aVV16Jiy+6GIcdflh0fCFT"
	@"lMNRjTgBwFGVmEkfBHgyu9p/7bXXcOedd+L222/Hc889h0wmE51itAJ5Esg4HCVhoj3y7TemJqvPUU1NDU4++WS87W1vwxVX"
	@"XIFDDz00Oic3TbHDUW04AcAxruT2P6N2tUP2tmzZgnvvvRd//vOf8fjjj6Ovry863RyXa8t3/dpRSfJpBojIjiyghoYGnHHG"
	@"Gbj66qtx2WWXxSIKXDSBoxpxAoBjXDHOeEEQRMl1AKCzsxN/+ctf8Ic//AH3338/Ojo6olOM135uiJ49sLp+7agkhfqW7Tfg"
	@"+775G02bNg3nnXcerr32Wlx88cWYMWNGdI7v+85fwFEVOAHAMWYMtdpPpVJ4/PHH8ac//Qn33XcfNm3aFJ1qr/Rdn3VUE7kp"
	@"i3M1A/Pnz8ell16K9773vTjnnHOQSCQAOBOBY/xxAoBjzLBD72wv/jfeeAN//OMfcfPNN+Oll16KDjc2V2fTd1QzhZIQmRW+"
	@"LQwcc8wxeO9734trr70Wixcvjo43Tq5OEHCMJU4AcIwJZhI3E39/Xz8eePAB3HzzzbjnnnvQ1dUFACAiFkLEbPqujzqqmaEm"
	@"baMVsLRX1NzcjEsuuQR/8zd/gwsuuAC2A6uLIHCMFU4AcIwquQPaW2+9hd/97nf4zW9+g5dfftkcxnY2PodjolPIZ0AIAc/z"
	@"7NLRdMIJJ+Cv/uqv8N73vhdz584FkDUP5NavcDgqiRMAHCMm1ynKOPXZGfpWrVqFX/ziF7jlllvQ1tYGABBCcL5YfYdjsmLe"
	@"hzwJh2j27Nl473vfiw996EM45phjAGTrWjjzgGM0cAKAY8TY2fXsVUsQBLj//vvx05/+FPfee68JhXKrfceUJXcSt50ATahg"
	@"Mpmkq666Ch/5yEdw4YUXxt4nJwg4KokTABxlka+/mBW/8W7u7+/Hrbfeip/85Cd4+umnAWjbvknH6yZ+h2MwQghIKWNagVNP"
	@"PRUf+9jHcO2116Kurg6AEwQclcMJAI6Sye0ruR79e/fuxU033YSf/vSneO211wBk1fzGFyDfdRwORxbjM2NpyWjp0qX4xCc+"
	@"geuuuy7KKeAEAcdIcQKAo2RsVb8KFLyEnvi3bt2KX//61/jlL3+JzZs3AwCklJyr5ncCgMNRHjnmAVq4cCGuv/56fPjDH44c"
	@"Bl1iIcdwcQKAo2RyK/Ft3LgRP/vZz/DLX/7SOPY5+77DMQrk+gnMnDmTPvKRj+CjH/0oFi1aBMBpBBzl4wQAR15Mv7C9+u2J"
	@"/8c//jF+/etfo729HXATv8MxJhARpJDwA51cqLW1la6//np88pOfxMKFCwE4QcBROk4AcOQlX9a+LW9uwU9++hP87Gc/i038"
	@"LozP4RhbjJ+A0Qi0trbSRz/6UXzqU5/C/vvvD0CbBuxQXIcjFycAOAZhJn4TfrRz50785Cc/wY9//ONo4vc8z6XodTjGGVOm"
	@"2KQbbm1tpU996lP49Kc+jdn7zQbgBAFHYZwA4IhhEvgAQEdHB/7rv/4LP/rRj7Bt2zbArfgdjqokVxCYN28efe5zn8NHP/pR"
	@"NDc3A4i/2w4H4AQAR4hSKspZnkql8Jvf/AY33HADXn/9dcBN/A7HhCDXNHDwwQfTV77yFXzgAx9AMpmMTHsuYsABOAFgypOr"
	@"7r/tttvw7W9/G88//zwAHc7nJn6HY2KRIwjQSSedhG/8/Tdw5VVXAnCOgg6NEwCmIOY7tz37n3nmGfzTP/0Tli1bBiB/HL/D"
	@"4ZhY5OYRuOqqq/CNb3wDJ554IoCsIAAMXdXQMflwAsAUxPd9SCFBgvDmm2/i29/+Nn71q1+ZwYABuInf4ZhEmERBvu8jmUzS"
	@"3/zN3+BrX/saFixYADDgB360GHBMHZwAMIWwS4ymUin85Cc/wXe+8x3s2bMHCO38xnbocDgmF8ZRENCLgNmzZ9OXvvQlfOpT"
	@"n0J9ff2g0t2OyY8TAKYItgfw3XffjW984xtYtWoV4CZ+h2NKYKv4Pc9DJpMBABx99NH07W9/G1deqf0DXNjg1MEJAJMcU0sc"
	@"AN544w184xvfwO9+9zsAzsHP4ZhK5E7oZrUfhg7S+973Pnzzm9/EwQcfDMCFDU4FnAAwiWDmWMEd492vlMKNN96Ib33rW2hv"
	@"b4/Z+e1BwfUFh2Pyk/vOmwWCUgrTp0+nr371q/jiF7+IRCIxKFrAHmMcEx8nAEwi8nn3P/300/jyl7+Mxx57DHDqfofDUQB7"
	@"bDj11FPpX/7lX3DWWWcByJoFABctMJlw3h6TCGaG72tv3u7ubvzd3/0dzj77bDz22GOQUrJdTczhcDhsjBOg53l46qmn+Pzz"
	@"z8eXv/RldHV1waX+npw4DcAkwbbX3Xvvvfjyl7+Ml19+GXCrfofDUSa2WeCwww6j7373u7j66qsBON+AyYTTAExwTKleKSXa"
	@"2trw8Y9/HJdffjlefvlleJ7nVv0Oh6NslFJRJdBXX32V3/a2t+HDH/4wdu/eHZkK3OJx4uM0ABMYWxK//fbb8cUvfhEbN24E"
	@"ETERuWQ+DodjxNjZBBcvXkw33HAD3vWudwFw2oCJjtMATECYGYGvX7ydO3fib/7mb/COd7wDGzduhOd5LoWvw+EYMaY4mBlP"
	@"EokENm3axNdccw0+9KEPYdeuXU4bMMFxGoAJRm5Cn8985jPYvHmzS+HrcDhGDeP5b7QBvu9jyZIl9MMf/hBXXHEFAKcNmIg4"
	@"DcAEwrxgPT09+OxnP4urrroKmzdvhud5bGx2DofDMVoopaIw440bN/KVV16Jz3zmM+jo6ICU0iQVckwQnAZgAmAS9hARnnzy"
	@"SXz84x/H6tWr3arf4XCMG0IIMDOYGYceeij99Kc/xbnnnhvtczUFqh/3DVUh5gUyHv7mRbrhX27A+eefj9WrV7tVv8PhGFdM"
	@"GnHP8/Daa6/xxRdfjO9973tRimEXfVT9OA1AFcLMYMUIVGAcb/CZz3wGy5YtAwAWQriJ3+FwVA22NuDyyy+nH/3oR1iyZMmg"
	@"VMKO6sJpAKoQM7knEgn88Y9/xOmnn45ly5ZF2fzc5O9wOKoJMyZ5nod77rmHzzjjDPzhD3+Iqgq6Mas6cQJAlWFybmf8DL74"
	@"xS/i3e9+N3bu3AkpJbtwG4fDUa3Yqch37tzJ733ve/G5z30OAwMDdtVBRxXhTABVhHl5NmzYgA9/+MN49NFHnaOfw+GYUBh1"
	@"v1n5n3nmmfSzn/0Mhx12WLTAcSaB6sBpAMYJ29HPJNrwPA933303zj77bDz66KPO0c/hcExI7DHt8ccf5zPPPBO33HILPM+D"
	@"S1RWPTgBYJwwErCpwEVE+OY3v4mrr74aO3bsgJSSncrM4XBMNGytslnx79u3j6+99lp8/etfBwAXJVAlOBPAOJLJZJBIJLBn"
	@"zx5cf/31uPPOO53K3+FwTDrs0MCrr76afvGLX2DWrFmR2dMxPjgBYBwwzjKJRALPPvssrrvuOqxbtw6e5zlHP4fDMWlJJBLI"
	@"ZDI45JBD6Le//S1OPPFEFyo4jjgTwBhibF/MjEQigZtuugkXXHAB1q1bF6n83eTvcDgmI6aGQCKRwLp16/j888/H//7v/0JK"
	@"GflCOcYWJwCMIUbSFULg7//+7/H+978f3d3dLIRgZw9zOBxTAeMX0N3dzR/84Af561//eqQBcKbPscWZAMYAW+Xf2dmJj33s"
	@"YyZJBhuNgMPhcEx2jJqfmSPnZ6UU3v3ud9PPf/5zTJ8+3fkFjCFOABhlGIxMOoNkMol169bhuuuuw7PPPgvP85yXv8PhmPJ4"
	@"ngff93H88cfTzTffjKVLlzohYIxwAsAoYor5eJ6HFStW4LrrrsOOHTvc5O9wOBwWRgiYO3cu3XLLLTjzzDOdEDAGOB+AUcKu"
	@"m/2///u/uPzyy118v8PhcOTB+AXs2LGDL774Ytx6663wPA8uKmp0cQLACLGz+Rnswhjf+ta38MEPfhDpdNo5+zkcDkcBjJP0"
	@"wMAAX3vttXzjjTdGEQLOOXB0cCaAEWI/PyJCEASQUiIIAnzqU5/Cf/3Xf0EIwS7MxeFwOIZGSglACwRf/OIX6YYbbgCgx1oh"
	@"3Jq1kjgBYITkpr1MJBLo6OjABz74Adx1510uuY/D4XCUiF1ISEqJTCaD97znPfSrX/0KDQ0N0QLLURmcADBCzPMzk/+2bdtw"
	@"zTXX4KmnnnLOfg6Hw1EGudkAPc9DJpPBeeedR3/4wx8wa9YsJwRUECcAjBA7xv/111/H2972Nrz22mtu8nc4HI4ysQUAMzeZ"
	@"CIFjjjmGbr/9dixatMgJARXCGVRGSBAESCQSeOGFF3DRRRe5yd/hcDiGST6nahMO+NJLL/EFF1yANWvWQEoJN8aOHKcBGAGm"
	@"mt/KlSvxtre9DW1tbZBSOk9/h8PhqDB2roA777wTJ554ossVMEKcBmAYsGKk02kkEgksX74cl19+uZv8HQ6HYxQxptYdO3bw"
	@"ZZddhsceeywSChzDwwkAZcLMyGR0at9bb70VV199NTo7O+Fi/B0Oh2P0MNUEPc9DW1sbX3HFFbj33nudEDACnABQJr7vI1mT"
	@"xE033YT3ve99SKVSLIRgl6jC4XA4Rh+TYbWnp4ff+c538u23355XCHC5V4bGCQBlYGz+v/rVr3DddddBKcVCCJelyuFwOMYQ"
	@"kzUwlUrhPe95D//2t791moBh4ASAIhgJUikV2fx/+tOf4sMf/jCIiAG4yd/hcDjGgHwp14UQCIIA1113Hf/iF7+I8gbYxzkt"
	@"QGGcAFACfsZHMpnEf/3Xf+GTn/ykS+3rcDgc40SuEGBSBH/kIx/h//zP/0QikUAmkxnHFk4cXBhgEewkP7/85S9x/fXXQwjh"
	@"Vv4Oh6PKIQCc/REAgbI/k32MSb7DOeeb3QyGNfEOmjLynT+65CYMIiIQEZRS+PnPfk7Xf+T6SGube7wjixMACsBgZNLa2/8X"
	@"v/gFPvKRj7iVv8PhqG4IIEEIp3sAAAcMruDkLInAgsBgEAOKAXAoVOTIAmM5VsaEgJ//nK6/XgsBnue5IkIFcAJADlFu/4yP"
	@"RFI7/H34wx92k7/D4ag+KFzdhot5VvnHJ9EkUNdch8YZ9ahpSSIxK4FkawKJBg8yKSGlnjiV8uEPBMj0+wj6gGAfI70vjZ62"
	@"XvS29cLvDoBBfnYCQhBIaEGDVeF2jDZGCGBm/Pd//zeFpdiRSCYskchhcAJADnac/29/+1t84AMfcA5/DoejeiBrtRvkjEk1"
	@"QOP+DZi2sAmzD5+J6Yc2oPHAGtQtqEXNzFok6j3IGoJMSAgQFHwAFC7YFQL4YBAECIDOtU8pINWXQWpfGumdGfS8OYDeV/ux"
	@"57V92LehE11vdsNvz0oFJHX7WIULqjGeYsyzEULgtzf9lq59z7UuY2ABnACQgwn1u/3223HNNddAKcVGreRwOBxjDQFgoZX6"
	@"grTXu0HUCEw7pBGzjm7FnBNmYdaJ09B4cD282UkwBQAYAXwECJCBD8VKT8iKIVSoPWAR3SiAgu0bQAQISQARBCQEBBJIhqKB"
	@"BA8wUhsDdL7UjS3P7MDOp/dg35oO+D1ZgUBIymonQlv8aM87QggwM6SUuO222+jKK690BYTy4AQACyMlPvLII7jsssvQ39/v"
	@"4vwdDseYQPkmRwEQCbC10q+ZWYN5p8zFvPNmYb/TWlF/SC3kDAbDh48MAij4AYECBYbQ63nSKnoy1xcqvKeA7fBnq+6JBYh1"
	@"u5RQ4Ypee91z6GvgSQEPHpKogUQtaADoWtuDTQ9ux1t3bsOOVbvAA/qaUhJAAoE/NhlTjRBQX1+P++67j84880ynCcjBCQAh"
	@"Rjp8/vnncdFFF6G9vR0uw5/D4RgrIgEAnP05nJCpTmD/M+bgwLcvwvyLZ6Hh4Hr4SKMXPcioDChccEtB0FJDeE3r+iwA1hIA"
	@"SJGOAScKd2oUcsa70NxgZgk9XzAEJAgKIAKHGgVmCfIUPBLwkAT6CF2vdGHrbW3YcPdbaF/dAUBPzIoZGOW5h4ggpUQQBJg5"
	@"cyYtX74cxx57rNMEWDgBANnJ/5VXXsFFF12E7du3u8I+DodjzCAiMBFIAMQMFehxufHARhz8jgU46JoFaDqpHiQYA+hHJshA"
	@"MSCQVd8Xvjb0tQsdYK36OTzenvTDg/TfrflicGidAJSJzVeABJIygVrUgXoS2LO8Hc/9cA22P7ILQkgoNbrjq2mfSQ60YMEC"
	@"euCBB7B06VInBIRMeQHAdIS33noLF1xwAdavX+8mf4fDMaYIT4ADrWIHgDln7odDPrgY8y/fD7XzgAH0w/cVCIAgvcJnEdrW"
	@"h8h6V0kBAPEjcwQCGW8Pk/48DIikQAMaUJ9qwrP/sAZPf29V5K0/WtgCihECli5dSitWrMD+++8fZRKcykxpAUApBSJCV1cX"
	@"LrzwQjz33HNu8nc4HGMG5UziCy/ZH0d+cinmXjoD6eQAerkHSGvnPyEJIpyYtWNgjs8AFxYAkLtatw/LPackAcCcWkQACBEk"
	@"QCAoBZDHmJGegT+esxy7nmoDCRq1kMFcDUUikUA6ncaJJ55Iy+9fjpbWlikvBEzZTx7F+/s+/uqv/grPPfccPM9zk7/D4Rh1"
	@"tH1aT37MjPkXzsFVd56Hi5adhFlX16ErsRf9mV7IwIP0JEjqCTlghgJDUU5ufMUgpZ38cjfBAIV2+uyG7BaDIfLa50XejUhG"
	@"W/wDquwW+h6QBJBhDCT60HpcS/gcKvI485Kbt8WEdz/33HP8nmvfg4GBAQBTO7x7SgoApsCPEAIf//jHsWzZMniex66SlMPh"
	@"GG2E1DNiEDBajpyOi24+BxfeewamX1WLLu5CX9APgtDHjdYESZzdRoCZZItpkpkVGApEDMUZJKkG/btT+m8junvpbTSYMO8H"
	@"H3yQw+yuUT2BqciUjIcw+f2/9rWv4Ve/+hUSiQS74hEOh2NUIUCEyXuSLQmc9KXjcdDHD4Bq9dGj2iEygBQSoOEl7uUCwkL+"
	@"axXI+2+uU6rgUfgy8YMUIyBgZnImNv9mB966d3uYLGjsJ14z/v/2t7/l+fPn03e/+134vg8p5ZSrGTBlfABslX8ikcB//ud/"
	@"4hOf+IRb+TscjlGHhACHquZFV+yPs//fCag/OoF2dENlFEjEV+MUJudh/Uvoc6dAPMqe66Lc+cBWIg+OFAAIUAzPk5iOmVj7"
	@"vQ14/OvPgX0Vq1c01hBR5Bh444030uc+97moeNBUEgImtQCQ+9nM5H/ffffh6quvRhAELr+/w+EYPQgQgqACRk1rDU755xNw"
	@"+McXok90IJVJgYVRwqpJIwAA2bE3CHzUJxpQs7cBT3zpRbz66/UQJKEQjNvkbzDpgpkZt956K73zne9EJpOBl/CmTN2AKSMA"
	@"KKUgpcTatWtxzjnnYN++fS7Ln8PhGDVIIAyFY8w9cz+c/cMTUX+ch17uhVAACwazScRTigaAo/2jxogFAJPASMEPMmhKTkP/"
	@"i4SHPrYSe57ZC+kJBIHKfuZxxqz2Gxoa8OCDD9Ipp5wypbIFTkoBIPczGYe/ffv24ayzzsKrr77qwv0cDscoQCAwSBCUYoCA"
	@"4758BI7++6XINPYik0lDSG+QvZyZc/zxBk/0JvxvaKyVOOkWZe3t4U1EZVa4xPoeTEZo4TCyIYNGrxlbf9eORz//NFK7U/A8"
	@"CT8Y/5V/LmYhuGTJEnrssccwb968KRMeOOkFAGZGEAQgIlxxxRVYvny5m/wdDseoIEAQkuAHCsnWJM798WmY/74WdPsdIOWB"
	@"pACJwaryXPKt9KtaAAAgIaECBekB9elpeOEfXscL31ujEwFJAgfDc24cC0zK4HPOOYceePABnbsgrCo4mX0CJr2IEwQBEokE"
	@"Pv/5z2P58uUu1t/hcIwawpPwA4VpBzfinXddiHnvm46OVDsEBKRQqLrl7wiJLBgAMiqDBq8ODTubseK9z+KF766BJKG1IUF1"
	@"f+4gCEwhOP6/n/u/kUAwGRfINpNSA2Awtpz/+I//wKc//Wnn8e9wOCqOVnwTSAqoIMCsk2bg8t+dAxyURne6Kwwvs9ZabCrw"
	@"qbKczbQGoBSfJXtdx9a5dpXB/PfNdQFQkXo/VlbI+pmgwGCl0Cxb0LMyhQc+9jj2ru2AkKGP1QSZYuzIgB/96Ef06U9/Gul0"
	@"GslkcrybNmpMWgHA5Ph/9NFHceGFFzqPf4fDMSoIEEgSgkBh//Pm4bLfnov+eT0YCHogicC5yvsJKQCEV2O2VOLhyl4GaKGZ"
	@"2PSLHXj4y08j05GBTEqoTL6wwOrFqPuN7f/uu++mSy65ZFIXDpqUAoBx4Ni+fTtOO+00bNmyxXn8OxyOUUFIARUoHHDJXFz+"
	@"+/PQ09yJTJCCEOH0y7m276zn/4QQAJAVX5gViAQIgO8HSCQ8NPRPw3Nfew0v3vgyBElAAhwM7edQbRjBRkoJ3/cxd+5crFy5"
	@"khYtWjRpnQInnQCglIpSO15yySV46KGHnNOfw+GoLASAKZz8A8y7YD9c/IfT0T+jG8pXEFLEJlMFnV6foABrIokV04kc/4q5"
	@"+w0tAGjHP6GrAIaZ9ogR5eQv60NGxX2yJwpiqMBHQ6IR/hseHvrEM9j6wHYIqWPqc1X+E2WOsZ39jBBw5pln0oMPPgjP8yCE"
	@"mHQOgZNOpFFKwfM8fPWrX8VDDz3knP4cDkflYcvmf/JMXPib0zAwoyea/HOZmB7lg+sFMDMCpTA9MRP77kvj9kse1JN/QmtB"
	@"jMBRSo2AasNus/Efe/zxx/lzn/tc5BQ42ZhUGgDzpf3+97/H+973vmjyn0yf0eFwjD+mjG3TkgZcde95yCwdADIM6WUV7cSW"
	@"6pzI2ANiq3BmRMvy7O5R0ACY2wwpf5iDOLwXh22UYMWQCUKTPw1rv78JT/7DC0AK4eQfVhlEWEp4koy5nufB93388pe/pA99"
	@"6EOTLknQhBYA7LabMI6XX34ZZ55xJrq6u5zTn8PhqDgkwvz2LQlcfdeFSJ7hI53OwPM8GGu/ngQt5znjSEcAs7ahk2CwMbID"
	@"ANkrTMtMQCqcluMeAwEQnUs5SgfjtR8JGKRCwQAgYw8AoAY5Isqs2t9qTxAo1CVqIXfVYOX/XY31v9+ozxLjU9BnrDBq/5qa"
	@"GjzyyCN04oknTiqnwAlrAshN9kNE6O3txXXXXYeOzo5JJYU6HI7xxVbhEwjsAef/+AxMOyOJVEpnuSspzY11iB6fBqvZB90b"
	@"Y2k6YGvT/wQqQFNiGtIvSNx91aNY//uNkEJLE5N58gcQ+ZP19fXh/e9/P/bu3QsimjQO5RNWALAxpRw///nPY9WqVc7u73A4"
	@"RgUZxraf8rVjsej/zEFnqhvS86DKDnbnyCSgVe32hBKf7Ec29RcWLvILLAogXZiIFUORQovXih2/78Qdlz2Avc/uC59BaBqY"
	@"Ahi/snXr1vHHP/5xTKaIsglrAshWm9Kq/1/+8pe4/vrrXbIfh8NRMWKe4Z6Anwmw6Or9ccmtZ6KD2vQqOCd2jqBV/LZDfCyN"
	@"Dtl5/429PauWDw8KJ25rNQ4gbhrgyDQQG8Zz22OZIfKRLUikJ36CduijBKExNQ1r/mkDnv3Oai1LTHKVfzGMP8D3v/99+sIX"
	@"vjAp/AEmtABgKvy9/PLLOOOMM9Dd3e3s/g6Ho2IYAYAEAQFQv7ge73roEmQWdiPwGSQ4Z/VP2QkXuc594f6CAkChbHs2lRUA"
	@"dNienZhIIAgyqE3WAVs8PP6pVdh891v6OUwBlX8xTJIgKSUefvhhOu200ya8P8CENQGYSb6/vx8f+tCH0NnZ6ez+DoejwhhX"
	@"foLyFM674QzIhQqpwAcJ7Q9gTPhFzPil3ysyB+TTHYwm2hkxYB9NyWb0rMjgzgsfwua734IM4/un8uQPZMME0+k0rr/++kkx"
	@"50w4AcB8CUby+trXvoZnnnnGJftxOBwVhwAIQVBBgCP++jAseNcc9ATdSAgPAEMxQ7CINgpj7UyOv3zTN0XxeGTfBfFVvwz3"
	@"UZggSIBzhmti1lkGOccezUYwIUAJsBKD7PWsKIxAMOGCCiwZTV4zNty4E3df9RC61ndDSopl9ZvqGH+AV155hb/0pS9BCIGJ"
	@"bHKeUCaAXLv/HXfcgbe//e0u3t/hcIwKJPTKuH5eHd678kr0H9CNgH0AKtKpC0u3rsIfB0fyx80E+bEn2uxkb5fcpRKOj0wD"
	@"RNkwQ1LRIVm1f3iVIINE0kNtfxOe++o6rPnhKwAAadn7nQgQxyQGuuWWW+jd7373hDUFTDgBwORk3rZtG04++WTs3LmTJ1NY"
	@"hsPhqB6M09tZPzoJB316HnrTvUCCwBzoNT7nRudrSp2sS2rDSAUA42OQRwDwVYCGRB2C9RIPf+oZbH9gp574mQBLs+BG1zhC"
	@"aLPIjBkz8Mwzz9DixYsnZL2AidVaZLUAn/zkJ7Fjx45JFZLhcDiqBzP5zzp9Fhb/9Xx0Zbp0HgCl8/ZTnsmfSYEpDKUriMLg"
	@"0L/C5HPeC3UP1mb9LfTq1/N31pfAdpBmVgiI0ZxowfY/duK2C5Zj+wM7ISQhUAzFqsxWTi3MZN/W1oaPfvSjMBroibSgBiaY"
	@"AGBU///xH/+Bu+66C5508f4Oh2MUMAvnBHDS146C35iGUAKM6hjkS28Ba48E4iiRESuG9CRauRVr/nEDVlz7OPrfGggLG43/"
	@"Z5somPnowQcf5BtvvHFC1guYMCYAI3GtfXktTjn5FKRSKTZZmhwOh6OSmNX/4nccgHP/cBK6uAvSXokLswofrAGIrsH2+qrQ"
	@"Orr0NVixCgHFztICAEERIQh81Hp1qNvbgEc+8zxev3kjiIRO/JOnkp+jOCZVcG1tLVauXElHH330hPIHqBoNQLHqUWZfOp3G"
	@"xz76MfT19U1IdYvD4ah+KFz9ew0Sx375UKS9PkjWtnUmAIIK+/izyG4xRIHNOrXQFpoVSOSOdwoEBUE6H4Fe5XPOtQiKJBRI"
	@"p/T1piO9SuK2S1bg9Zs3QiYEGGEVPzeclo0xP/f29uL6669HKpUCgAkzN1WNAFAs13UQBBBC4IYbbsDKlSshpWRn93c4HJXC"
	@"zvWvneAYS96xAC2nNGAgldIr/nEq51vKfZlZp/bNd5hiMDFa5Szs+H0H7rjsfrQ9vw/SEwgybuIfKcYU8Oyzz/J3vvOdCWUK"
	@"qCoTgGmL3dmN6n/VqlU444wzkE6nnerf4XBUlGjMIUBAgGoJb1t+IZJnKPgDAYQUsUV9oem4lGC/QhQa0WIrf2VfVUXe/iYb"
	@"obbxZ7MQBkEAL+mhMdOMl/7pdTz3nRdBAYE8QPnGqODG0pFisgR6nodHH32UTj755AkRFVBVrcuVdO3MS5/85CfR398f7Xc4"
	@"HI5KQ0QIlMLCqw7AzNNakE5nQJLA4EjpPyi1r7UVOiZ2POnVOsPE95lwQuvcUJ0vikoRlimBJEASDBGaKgIEwQBqkzXwttTh"
	@"wXc/hee+9SIkpP48gRlvCxkkHOVg5qRUKoVPfOITE8YUULXfuZ3t74YbbsBTTz3lqvw5HI5RRbAA1RCO/ptDkBYpePB0yt8y"
	@"VP9mVV7awZXJIxzzoWLt7NeUnB6m9H0Qb96xBVJKKKWgrMx+1T5BTSSMKeCFF17g733vexMiRL2qTAA2ZvJfvXo1Tj31VKRS"
	@"KVfox+FwjApEpD3/A8bcs2bj7Q9cgH2JfQhd5IqOO7lq/0gtX+AcpqzdvVDh31ihHypkAsjeK2Ctf2BWYKEwTUzD+h9vxRN/"
	@"twqqJ4CQFAvxMwIKczzBcHVPV9WPMQUkk0msXLmSjj322Ko2BVRnq0KCIMBnP/tZ9Pf3T/iiCw6Ho3phAogkGIyl71gErkmD"
	@"lB+p/kWRFX1c7a/AUFAcQBBFm538xyQQiiv9cyZ2k8yHoSf9cKMwrA/agAAFRJM/FCAloaF/Op79zOt47DPPQfUEIEGD4vvt"
	@"xZRL+FM5mHUViP7+fnzuc5+r+gRBVSkAmNX/z372MzzyyCOu0I/D4Rh1gsCHNz2B/S/fD/3ohYAoGp6cxfYCGCcYgMygvrcR"
	@"D33gWaz58SvwhJzyJXzHAz/wjTMg//jHP67qqICqMwEopUBE2LJlC4477jh0dnay2e9wOByjgRASSgVYdOkBuPjOU9Ap9kJA"
	@"hn72Q5F/bBKUTQaj2J4ARrLu4shvn622KfiYhmY8+fE1ePUXGyATAsqv3pXnZMeo/BsbG7Fq1SpavHixNrdUmSmgulqDUIVC"
	@"hK985Stob2+HK/TjcDhGG5PBb/HVc5FOpBBkCAErlLaqFyCIcMLXJXwBPembTZf3NVshssr4MKgPJAAR8xHU5gJBApIYghgc"
	@"+KiVddh2Rzte/cUGCCkQZFyo9HhiFrJdXV343Oc+V7Um7OoRAFirTqSUuP3223HLLbc41b/D4Rh9COCAUdNSg/3OmoF+7tfV"
	@"3sq4BKOYR3021E+nEizVZBA66plT8x3BOgKw3m/AK79eH55Fw8kZ7KgwxpR9991386233lqVpoCqEQAUKxC0xPTVr34VRMTV"
	@"KDE5HI7JBYXB9jNPakX9wXUIMirMB1zeLFo0TsBUCCSjVRhKAAhd/IZM1MeokUl0re/Bjid2hStNlbdEsWPsMRrtv/u7v+Ou"
	@"rq6q0wRUjQDAzJBS4jvf+Q7WrVs3IWIoHWOPnbJ1OOcM5/yxolA7q7X91dSWkWBav+iCuVA1GV3ql0gXybEmUqOGz83VPziU"
	@"nzA457/ta18o9U52P4UCALNVXMi0gbOOfYoZCSSx58Uu+Pv8KFqBy5dfHKOAUgpSSrzxxhv4zne+U3Xz2rg6ARrpSCkFQQKv"
	@"vPoKTjzxRBfzP4HQSVKAqDaaNegUioO2x6Vi33C+VUy51wfsCcqup8bgaEDn3DPi98qzCss9J/e+edW1g64Rv+dwJtIoB3wJ"
	@"5F0VxhqdcyXW/+PoZ3t//mQ3E+6dDTXyVEt410OXouZUhu/7OicAcSzunkzivjyXGBp70C9l3VXC8aQQBAGmJabhle9vxVNf"
	@"eiFM9hNk2zjBvo7JiBGSk8kknn32WTryyCOrpmKgN94NiOprC+DLX/4y+vv7o4xVjuqHlZk0Sh9pSj2y1Imt+PXLv0Zl7lve"
	@"34d7z3Ko1D1M0hx7/mezMh1aZ11VGJVs8yHT0HhkDfpVbyz9bikfZST5/8tlsCAairXmxhTJbY4qwXj/DwwM4Ktf/Sruvvvu"
	@"8W5SxLgIAPYqIfB1+sQ//vGPuOeee5zj3wRBKykZh7znILQeNw0qYHieBwoFggAKKgi0NyyHtdFJ6AFSkh6xGKGK0yzFtdqV"
	@"BGDbSHPLnzATwGwJiQyjKRVEkEJk07eaKm4AEGqcACDQN4cKFIKAtd2UACIBKUUs/SsTgABZjQEbVS4DLHX2NWYIIaPWRvHj"
	@"4HB1DwhpPlv4WUxKVtJhaCRMBjn9eAgEVub5EIQnsw8jbLNS8YmdA7ZW8tFSHYKiAvYgJaCYoYIAfiaDVF8KfjoA9wGZHh9B"
	@"n4I/4CPVl0a6z0emLwPuZQS9Cv5ABpxmfZ+CfcN8FpNFzxIMOK45GHeNQdiU+SfOgdcoEGR8QHh5TfRM9inhTEsKpU372S+e"
	@"LLU+09DaABOhoH+xO5AOUswgg/q5NfrPgXKTfxViVvzLli3j2267jd7xjndUhRZgXDUARjLq6urC3/7t34a7XO+dEIQrp8Uf"
	@"XIADLm/FAAbgwYsEgwAMBR/Z0cjYNsOJLdqfjWZW4d8op0IZF1CHKmt/tliLgNT13KJMaUb1LS0luNJTExQYAYJwmtbX8MLX"
	@"gqKca/FJVkXR4eFkH/scZl9u+3XL4maC7DG6xbp9KgwDs5TPUfvN/VR4flRUJjrSfibZ56yvLSAAcPiERHRtFR4to+uqlAJ8"
	@"gH2C6mdQP8HvCZDqSqF/Xz962/owsMdH7/Z+9O7oRWpLBv17+tHd1gO/088bGk8gkAxT7ioVCVTjOWER62e032kzECAdNWc0"
	@"V/JcoYsTEQQIAXxMX9oAUUtQAxyZNRzVhZnbvvrVr/JFF11E9fX1kRl8vBhXAUApBc/zcOONN2Ljxo1VGSbhKI6fSqE36MNA"
	@"egBCUrQwUmCAA0TuATy40iMAEHPobCWgKDuZkTVKssj2CWKRteJbZiJFZqVvEqyaUCgRFkjJensDZqUUOlJRGKfNevAkIUM3"
	@"LsrafFV2ta69rE0VtiDUSCBcDQ6GlfYq1+0rJPFz1GYlTNsIZNugY6XhwjSxzFnVBOI+ErbgQrYd2VLfU0AAcaTlCFUPeqsB"
	@"UMegJj1pCwgkAdShETMxDQnUhmKEAg8QMp0Z9HekkdqeRvemXvRs7Efv5h7s3dSOnm196G3rheplfR8LISgSKMGMMVsDUJhg"
	@"TAINR9QizT7KGhKHWcAnJgAUuERpU4L+HgMOMP3AZjQvbsa+V9urztPcoTEOga+//jp+8pOf4Ctf+cq4awHG3Akwyj8dFkjY"
	@"uHEjjjvuOPT29jrHvwmEIAHFCpfdfTZmX9GEAb8fkDTE4G3W05UJPrE9pAHoSRYEGRtVLY1BzJZg+hrHBmStxo8uaB2vImHA"
	@"Ls9e0mrO9mcRIlaIJR+FBvBBK4VQ1U+cXcfHZw5bGrB+tgQVsrLVmWeir6nNLEzh9clUn+fI1h85ypG26oC0lkMigQQSkJBa"
	@"5+MT0nsUUltT6FrXiz2v7MGO1W3Yu64TqbdSCFJxiUAKCZYKrMI2cGl+BaKAdqjg8aFH9vTFTXjnSxejp6kTPABIj6xHZ2tU"
	@"LDX+0M0pSKGPEr9mfq2Xfa4MBZCAA7TI2Xj4A89h3W/eGFT4x1E9GIfAlpYWvPjiizR//vxxzRA4bhoAo/r41re+he7ubuf4"
	@"N8GIVpbGvh4NTeUOjRytRrlM3ehg1Vlxr/RcZ63ofIofn2+CLtSykibrQj8XIV8bignHxs8g5uhXwvPM/YzmvmTaGgoAkUIl"
	@"+j/FNBIiND0HSsHHAPrRF/pRCAgJiLkSybkJzDmpCfPRjKOwFOndAXo29qF9fRc61nZi74ud2PtKB/q29QEZIPIBIQGSoXBS"
	@"wSFChYVbVC9jx+/bMOfdrVDNPvpVH9hnSCHDzxgaeUYwp47GdBxp0RQhkBnMPKkF634DOBtA9WIm+7179+Kf/umf8LOf/Wxc"
	@"571x0QAYVcjTTz+Ns846C0EQuNX/RMI4qDHjymXnYublDej3+0INQLFJJ58GQFmTXWVsYbYGQNmmBHseLjJPZttjH895NQAQ"
	@"JQgAdjEW2wxRRAMw1DGx45H1c1CFBn7beayAU1lkWinyc+y+tgAQWiIYHJWvJSJICDAEFAKQ9liEYgUmof0BCKhFHZJIQLKH"
	@"3m192Lu6E7seaceOZ3Zh36udGNiVit1XhJqmXM2A8TDRz6G0QdUW4GYc1YIjPnIgFrx3DpKzEujlbsBXWitE+mscvphbQlti"
	@"vw2tASDji8JAwqtB7xMKt124HJzikUkrUwQSFKnOxnLuMVqARCKBp556io499thxMwWMmQBg38cIAFdccYXz/J+gmIHzqmXn"
	@"YublTegJtAAgAu16psDRiGZU1Axky65GPgC2R3Tcxl1ue/LuL9C9C02UI3HIMYKB+ZzDpRTBoKRzo8mdYw8iSnSDwUVq8k1w"
	@"Jv69HGIaFusaHLaRw2aFDhYgYpCnDThJaI92lQH8bT66XkjhrUd3YNujO9H+cgdUOvtZdMre0s0EsTZaiR50PhJ9gdbDm3H0"
	@"p4/AIe9fiKCpH93cAw4ASQRWum/HhJ+c78V8xmJE74ItZJbRds75RXhA/Z5puOWs+9Czrjd0tHRCQD6Mut1eeZOkopEtlcbz"
	@"PPi+j6uvvpruuOOOyCQ+1oy5BsBIOg/95SFceNGFAMBO9T/xsAWAGZc3oifUAHgKwBACQOGQqMoLAHEP+TJX1mUKA7YAYAsY"
	@"5V5nOAJA3nPYZLJTIxYAjOainPGCrB8EUxh3ETbNvitxtJINSIAVI1A+IBkJ6aEOtUggAe4WaF/VhS0rduHNe3Zg94t7AN+6"
	@"n9QShj3xlaNNMaGfJjxzv5P2wzGfOhT7XzsT6doBpNJ9EEqAw0gGYyaJ+fTlJlMqQDkCQF5zUO71WGG6bMaK9z2DTX94y/kB"
	@"FMAWjGYcOQMN+9WjfX07urf0jJnzpPk+hdAOyg8+8CCdd/5546IFGHMBwFRJOu/88/DIw4+41f8ExbwsVyw7F7Mub0BP6AQo"
	@"9fJHD/W2id1MjmMtAPDwJoNi1yx4vHXJqhAAQIiKzwxTAIhMHsIcX/54QaEAYOWnyy8AAFAkstENpEK1QZhLIkGQ8FCDWqge"
	@"oG11N9oe6sDmu97CzlV7EEbxRYmKzFiTlTpKm5yFIEAQlK/75pxTZ+OYLxyC+Ve3YqCmH6mBDDzP0zJRzndS6vNhoKip3r6q"
	@"IBqkVcg9TQUKjckGvP69bVj51echRFaj4dAIKaACBa8lgXO/cxoWvW8+uI7B+4AXvr0WL/5o7ZgIAeY99jwPmUwG5557Lv3l"
	@"L3+J/I/GMixwTAUAI+HcdddduPrqq93kP4ERRFDMuPSuczD7ynr0ZvpBnozZx+N28ALfsygg8dqDl1EdIyyNCgJEziRirb5j"
	@"KzLrZ3t/SQO1KOFFVNlEP0ZNHk2a5hDrMjEzgXnhc44p2JwSTAz2+xyFMZqVphU1kL0mgUmBISLbvb6QLaRFF0DOUx+60SXA"
	@"pCI/hvh4lDVhCNIygWKGIgWSQA1qUItaqJRE5zO92HzPNmxc9hba13REV5AJAVYAh0oQ2zdgqKgBo+Y3K8bFVx6A4//ucLSc"
	@"3oh+7kbg+xDCi30XBftV7BkW0lZZ97afQh4BwD5J+08RapMJdK1I4Y5LVmTDO50MABAghYcg8DHr5Bm48Ceno+EED53ohgp8"
	@"eDKJlsxM3HHeCl1QSVDobDo6D88eF6WU8H0fd9xxB1199dXwfT/SAoyFIDBmRgcz2GUyGfzzP/9zuMv1zomOUZfm2kErCYeT"
	@"PhFBRFn98hxksu9Zm0J2s/dXFDPxD+P6o+38Grt+ntUFk06hxMOMaa8UpdjNQVrNL4WEUBLpIIPOTBd6kx2oPws47juH4F2P"
	@"XYy333MxDv/gUtTOrEWQUVCBgiCAvDDCo8S+yorBiiPTwKa738Kdl6zAy//fJjR2tKAh0QjF5WfeK3eVZ3+Hhc4VAkgjjcbD"
	@"alE/r1aHaY5jgplqQZtqCEHg4+D3LcE77r0IyRMY7ZlOEBM8kYCfziCV6MWiiw8AoH09dDcZneeXr5//4z/+I6dSqcgsYI4b"
	@"7TlyzAQA4+Twpz/9Cc8++6wL+5vgDO6Wo1iAlKx/CXl7raKs37S9VrVrqedbw1aaod7XqCS8va/Ua1Pl266vVzVFQUuH9OAu"
	@"PAGwRNoP0J3pRM/0Tky/rBZn//pYvHvlJTjjX07EjONaECiFwNemBiFEqFXikvoDh/kRSBIyPT6e/H8v4E/nPog9d/VhmtcM"
	@"klZa59KaXhaFNAOxY4gR+IzEbA+th7UMOm8qQpLCWiWM075xIi76zenobelEfyYF6Xk6OoV07g/FQN1BCQCoWDRSKRit+KpV"
	@"q3DTTTdBCIHAHzut+Ji9+USEgYEBfOtb3wLc6n9iY70fJAiMAOAAQikQZzebaCImaNV6uJk5nYzzljFX28dY8eiMsKhqzjtq"
	@"7L4stJZAmMx7bDkhUv6tELE+qjjaBBtTBKK2BcbUHn4WNYS9eVD7redgY9/LaI8VZY9n+xjOtgfI+iEMWtxbz9YMAcSi8EOJ"
	@"LmCOz1fithTyH08s9P0LDkfa3MTaBhD6CFCULZIpAAsFIRkUKAxkerFPtYEPTuGwLx+Aqx49B5f/6QIsuWYBRJOACgIQE8gT"
	@"YMHxXPuDbx1tHOgvQkiBttV7cec7HsTjH34JiTfr0JCoR+D72tYANfiasWcYPsliPh3Wlq9J0blkTBVC902PMPuEmfpPJdQZ"
	@"mEzosNPw+YRe/bUza3DZLefjqG8eiD3YAV/5IA8gKAgEkIp1Em4KMH1+PZAI62+MkWbObESE7373u9zZ2Qkhx+57G7U72R8u"
	@"CAIIIXDLH27Byy+/7Fb/k4xKrf2Jwn4zira3kahfJzu6FoLeJhKxUsrEEFInIEqrDDr9DvTVd2PmO2tx0a2n4poHL8PRnzgM"
	@"NS1JKD/QPhwiWyhpSFiv9knqNM2v/Go9bjt3BXbd0o3W5CxAGue73KG1MvqnwmYm/QwC+Jh1SrP2kVGqfHXDBEeFApEKGLOO"
	@"nYEr77kA+13TiPagDYK8UOjNPjsjxAcIkGitAdXoaho8huYTox1fv349fvvb30Z+AWPBqIsaRrrp7+/Hv/zLv4CI3Op/0jH2"
	@"o0yhO45FS3jQD+Uz7HaydS7H/hkhuUaSif+OEhGElCDF6PP70M5tSJ4U4PSfHIF3PnERjvns4aiZVQMOFARLyDJWXhxoTYSQ"
	@"Al2be7Ds2ofw5KfXoqGzBbWJeqh0rm9AhQSAIlcRRMgggxlHNSM5MxkKCVNHAtC+GhJKMQ5530G44v5zIE/y0ZXuhCCZRxWW"
	@"JYCCmAbIOl0ua6wx8+SPfvQj7u7ujvkCjCajLgCY1f/vf/97vPzKy2HCDbf6n9BYk1CkCmcBJp31DSRBJEEBg6IQdKH3kYyp"
	@"020kk3bAMWnX8mysGGSr4JHr1a5NCSp0AIxhXScyDRR5xwodw8yRSjqqA5RzbuSsmHNf41gGFdYgCDUSZr9Rc+c+H2JLG2Ed"
	@"S+G/torcPPOCn9FuDxl1tfkUkT9+mGnOVttn1dscK4PLOcfEbmadZ1sX9LUFceznuBVi8DXZ+PCRzjhomz/sydHsFwxtFhIC"
	@"BIG0n0G7vxfeYQFO//cj8N7Hr8BxnzkSXotAECiIMEMhjCWl6Lyty0mT0Oanl/7jZSy79CGkVgZorp2mcxko1lUoKWt2UaSi"
	@"Lfpuzfccmsgsy0POs7Lvnt2ItCYjwwHqD6jHjMNas9ebAugQP4aSCmf/v9NwwU0noX92JwLfh+d5YARgDjelO5j2AdB+AAEY"
	@"Xp1EXZNOQjXWj81oAdatW4ebb755zLTkFRcActVTUkoMDAzg+9//PojG2dXYMeaU8yKx5ck/1HFTRYtUamKZCUP4YXJNMYwS"
	@"ogCGurTt25Gvj2jnARAJpII09gbt4KUDOPWHR+KdKy7BYR84COzp1b0wE3Yp9zWCqSTseroNf7pkOTZ8fydaZCukJAQqKOhr"
	@"YpulTDXLYWH8PnyFIJFBy/HTYvsnMzrpkULDonq87c8X4fC/W4Q2tOnsjVIMMvlpN5nQfyTsJz4HQIKQqE2EB431p8hqAX7w"
	@"gx9wX2/fmGQGHNU7mNX/n//8Z7z88stR9S3H1KEch1pFpcXDA5NBQV0aE+Nzlj9a5jtjOJ819xwusN/sU+GIJ4gghUAm8LE3"
	@"aEfyOMb5/3MC3rX8Eiw4fz5UOKmbEtcltSXQxwc9Cg9/6Uk8ct0LqNs3DbWJurDMef4LRbqXCkw6xIQM0ph1fGv24pMVQpTx"
	@"cO5Zs/GuBy/GjCvr0Ra0gZTQvh0FzosIVSisFFgoeMlxq48XaQFee+01/PFPfxyT+XJUBQAiQjqdxr/+67+61f9khREmkUFU"
	@"NS5KQBcNngxi1mVxlS4EY7YYYV34cldeukocR6p/I3QUVYNXClttH9vN0QbkF4Si5DwlaDyKJS6KTAnC2ohiK2JbVR6LsCjw"
	@"bAo/N+19rz3wc6MCho4OMPHV9vNhgs47ZLXH3DfXW76YOUabP8x3IcAsoDiMMlAiLHFMYCIoHXYCkIInGCmVwm61B43nerjy"
	@"vjNxyS/OxvSDpkEFobmoxD6pAt14IQiv37wJd1z8ENLPe2j1mnVmQruwD2dNVSZqhC15w3x2bb+WUExxtb/1fSPcJ0gggxRm"
	@"HtEC2Si1uWkSagFIiNAhk3HYXx+My+46A8GBfegOepCQAiR1FIQud501P+rfOUw+pb8PAiBYIOElIWvGTwAAslqAf//3f+dM"
	@"JjPqWoBRu7rJaHTHHXdg1apVkU3DJaeYXBBGoLaEUcHZP5eu3i8llK8aMMJRtbfTpvCzzU5BRc3jha6LPKp+ylq7KwsV+Dne"
	@"ZmZtxxdCotfvxT65Bwd8uAXXPHYxjv/sEUCSQm2AKG2VzoBSDOEJtK3ahz9feg92/KETs2QrFPxhFekx3urFIlko9IBnKNQv"
	@"TqJhUX24fwJ1vBzyfVYd368gagROueF4nPqrw9A9bR8yfhqezNYCjY8lYZ/NU0+aoPu59LxYFr7xeG6mUN4LL7yAe++9V0co"
	@"jGK23FERAJh1zeNMJoPvf//74a6pY7edUoywB7keMTaUPVGXIABUiph2opIM44KeFBDKQ2emGz1zOnHSvx+Bdy2/FPPOnKuT"
	@"/bBZcQ8ttJhwwVRbBndd9xe8+O030IoZOk9/kOtEWcLHMf8rcmsigAOCaA4w46jp1omTAyEFOGA0LGjApbedh4O/NBddfjuE"
	@"kiBPFgkhLtRv9e86lHT88ybYtQh+8IMfsNEIjBYV/cSm4UaKuffee/H000/r7EahFOOEgMmBKd+Sm50uf2clkNA2udyXzFaD"
	@"a+9+o5QbmlLU+6wbNaov0VDzTKTOHqWuHz1DywySGwFhp0S2KZSgSVD4PeQxAWQ3e1C11f62OSCLUAU0IQWiQgp+XrPlmgPC"
	@"P2i1OOst517GyjRoVlQmogLwiYGwcMxefzcazpG46oFzcOa3TobX5IEVQ5biG8DaL4AEQD5h5ddfwEPvfx6N+5rhSYFgQJvE"
	@"Ii9/zgpD4ekxU4liKwImz6PSVhAGKW0qWHTW/vp58fisZkdKrJy0IEjpQQUKc8/ZD2+7/wK0XpZAX6YHUtSCyQNYgJQCqQCk"
	@"AuT2SWIdoaT7ZXhtAbCQWgMEihfxGGPM5zXz56OPPopHH300Nn9WmlETeZRS+MGNPwAwsVVQjuIMVaGu3MQ+rqeMHSXl3i/y"
	@"/VYqcVAxU05ek8FI7mVpImPZ2ML7q5z6vAmRQF/Qj321bTj8/1uIdy6/BHNP2w9BoLTKXQ7dY006WiEJ6363Efe88zHUvNGE"
	@"+voaKBWUZUIzkTLFPhcxwYePWWe3wpsmh2VyqAaizxO6lQSBj8OvPxiX3Hk66NAUBtIpJETSHF3OleObEQqViipAjgexQl6h"
	@"A+CNN94IYPTm0IoLAEEQwPM8PPLII3jk4UdARK7i36SmiHOa/ecS38+JOVRNXooPO/bqf/gM5csx8j6RVf1ynr0xK7HlfEgA"
	@"AlIQgkAKaM+0oeZUxpX3n4tjP3uEnnQDnX7XnFMICrUB0pPY/ugu3HHFX5B+mtBQ0xBmfStDCBhqp2D4QQaNh9RgzkmzdL6E"
	@"CboIozC+H3XAOf9+Ms78+bHobepC2vchvMGVRE0kUb5oovz9SDuDCgDK95HpTRc5duzwfR9CCCxbtoyfe+65UdMCVEQAyGff"
	@"//GPfxz5AjgmI3HnGoOtxpQINcpA1lM/z+rFVPnTVxt8jO3ZnptYJlLv56ivyfxO+poK2VrbuccPqg0QHiORrSmQ287oKcQm"
	@"r6HbFs/DP0qYSSw3xjzHFGI+jwh9oW3Veiwxkf2sECZ7AgFR5nVCKVEAdnSGTbmRGrG25VwHdttNsiQwKEx2RNA1D0jpKoig"
	@"0CyldGpfwUIfz4jsW9oOC3jSQ8rvR3fjXpz870fg6j9fhIZFDVB+mH54iK+EAQR+ACkJ7a934rarHsTe+wYwraYZQaBik5ep"
	@"Z5F9L3KuVegdMX1eAfAUDvnAYn0CsfUOVTv6WUpJUH6AhoX1eNufzsfBn52Hvf4eQCF0yBThO248+lU8ws/W8NjROoww1ZXQ"
	@"Y1V4np/yMdCX1vcfJwnAnkuNH90PfvCDwZ+nQlqxiszOZmAxtos1a9Zg2bJlICJ2cf+O8SSWbCZnpTnUi6TVrZVpR+7LO1q+"
	@"MBSWMi3WhgrcpQLXqG60/JYrNOkFjdYG7MXstzfiPSsuxYJL5utwQVGCXwCAINBJg9J70rj33Y9gz209aE02IyjTHFCw7UTw"
	@"hESf6sOid83F3PNnIQh0FMNQZp2qIMxqGASM+efNwbseuAjNl9Wjw++AJzyIyAkzPNwkUCq5a+eYAFiLtEGPwkB3KoxcVuPq"
	@"r2Zq6BAR/vznP/Mrr7wyKtkBK+4ESET46U9/itzaxg7HeFNMPVjo+IkUugeMxdQc1/hMZgrOk0TwpERXpgvpJb247PazcOzn"
	@"j0BgVpclaHc4FAJUb4B7P/Awtv2xHa2yRQ/6I213+D9WQKqhH+d8/yQk5yQRZIIozK1aIaEncqUUjvzYUlxyx+nwD+5Hr98N"
	@"KRMV6uBa7U9gXfSHAQGJ/o4Mgh6tZq+GZSszR5l0f/nLX8YiBCpFxQQAs/rfsWMHbr75Zrf6n/SEqkmOS+Mxr2WiaLPV+Lkq"
	@"3yET3Zgt5+Unzqr+4p7kClBBtFFYopVCT2/KUR/HEgZRqEIlxMwDsdz+RdT4TNlsc8b0UOilLVSeOKb+zTEb5B6Ta2JQ1kKo"
	@"FG2DKZVMOc851obwmen6C7pGAMJkKnpFOfQwMlqCVCnXjYssKvtbWIdArzhZ59MnDj3DMch5NStAMhQpkEdIBxl0Jvfg5H87"
	@"BBf84jQkwigBUYpzYKDvpXoU7rnuYbz12z2Y6c0ABwoQAhx+nzCq/SImJF1KW8fmcFgWmzyBgSCF+mMTuPLm81E3vxZ+xtda"
	@"cxPFUDUCLukSvooh6yXOv/E0nPGfR6KnsQN+EICETuATHc3ZqBK7Lggr6NrcClGZaWKT7Ecr/sEEZm324fBwQhJ9u/qh+qpr"
	@"zjK5c2666SbeuXMnpJQVFQIqKgAQEX73u9+ho6PDrf4dY0K+CW4k+fPta8V+zjEfGMZSnTrS9ylfcpPc58ewBQcM2u+II4SW"
	@"+PalO7Hww7PxzrsvRfPS6VBG5T4EHECPwgOM+z/8GN789S40ey3IBH7kf1Cu6cY+XgoPvX4fms+twzUrLseB716CQGnnxVgZ"
	@"5fGEssV8pi+dhivvOh8LPzcLe9NtWuIq0MSCCpohpZowfRmF/kqKkYBE3+YMAP2dVkveWpMeeNeuXfjDH/4Qmdor9b1VTACQ"
	@"UiKVSuF//ud/4Er+OsaS3J42Gj0v12O8GqhEWwpdI9/+avrs1QSTHv86092oO1vgmvsvxX5nzIIKVAmagLA6pCCotMI9H30Y"
	@"m36zC9PldGQymcgRcURIQm/QAz4kjXNvORGX/PkczDtzTuQcR5JKMluMBiT0dKyCAAsum4fLl5+N+vMJXakuCFFT9NyCfbfA"
	@"7G1rgVjnd479vfeN/rBR1dnXf/GLX3A6na6oGaciAoBxVrj//vuxZs2aiqspHNUIR/9Q7l6z0sxTBreo012BVXZUxpODgnUE"
	@"CqnTs8eW1tW1VphjJYOFtc/k/s+7KhM617hA4RfUdiyTCCMNkMcsEqqb7XvZ5yr7M+a0J/f6xnZoNjtSQ+jk/AiMqcLEyIeq"
	@"7gBc8NkCCIMAQ1V6gfz/+b6jSjGSlZodNUBWP2ZF0WY7jhRKwqPNJgwvkUBvpgepRb14+53nY8kVC0rXBKjQSz9DeOAjj2P7"
	@"zfswPdkMP0gDFEaWcDwMzP4eKcxwZDdN94fwOxFAOkihM9iLWe9owiX3n45Lf3MWZh7fCg7KL3xUCUgQWAEsGSd+7Shc+KdT"
	@"oBb2IZ1O6RA/YbIlho6t1nfBHECFJX4DJgRM8JH9LkL3fhAJsMzu5+hdYxCr0GSnDVt7N+zVzw1cPZYRZIvqrV27FitWrKho"
	@"euCKRQEAwM9+9rPY7w5HJRjP/lRSpEDOsaMp/JYSTZAvlHIkjFde9IlS6yHyHYCC9Dyk/QF0t7bjgltPxuEfXqo1AUJE3nkF"
	@"n6cCQAxOKSy//lHsWdaFpmQT/EwQHT/8PqYFSAGBgXQ/ehOdmPP+Frzt4Qtx9r+fguaDdeEjMKJogUpHDESfmwDhCbBi1O5X"
	@"g8v/cC6O+fbB6KzphPIFpOeVVnMhfvWSj8wmfYJewEgBSgl0burSf+fq0gAQURRO/8tf/rKi1x6xAGBsFK+++ir+8pe/QAjh"
	@"Ev84JhWjNRhU0yDjGAFk/mEIBQiSUL5CR3IfTv+vo3HsV47U4yQEiqVFYeiZhwQQ9AW4/4OPouuRNOprauFnAgjtmThsW1QU"
	@"Xx7G0Pem+9Db2ImDPjsPVz96Pk779vGon1+naxgwaVVzpQW/0FyifIX9TpqFdz5wMWa9swH70nshlIAYdire3FU7ZffnuaTZ"
	@"pZiRAMHfEaBne2/OX6sHM8/ed999vP719RULCRyxAGA61e9+9zv09/c79f+UwYx6YVoYo8IGgGGugo1X7yAsdby+x1Ar0mxS"
	@"mlgSHPsaOSr3cih0nZKun2NKUHmelQpts7mfe9BzyHcvxaDwOdohjzHzAcfzyzNz9OwLXXOoe9twntXjUMeXs9K3zSSVwn4W"
	@"+gGGm91OJl2Sl0lbShi6xLA5nAmKFFgEgAQkC3TyXpzyvSNw5r+cAiXC6xUVArQnO0mJ9N407vs/jyJ4MYGaZK3OOmglbDLH"
	@"lxrWGruPUCBPV8frTHehf04XDvvaAbjmyYtxyjeORd2COgR+EPkIVEQnLvVHD/wAh33gIFx53znAUWn0pnuR9DyQGOy8S8LI"
	@"IIQc21W0RUmAOHRsjOxngBYAVJjsR29sJ61iQhI16F7Xh1RbRicIqsLpy4QE9vb24tf/8+to30gZlgBg59KWUqK7uxs33XQT"
	@"ALjQP8eoY1TcpUwcY6GWnyhU2jQwXkTfe6H942gy4FCtbFbyHiTa/T045stLcMEPz4AS+Vekg64TVhLs396P5R94AonN9RBe"
	@"WFIdQ6nm86sJ8kaBQEF6BAQCXX43ggP6ccw3D8S7Hr4Ix37hcCSnJ3S4ImP4ggDpc9lnKA8484aTcPb/nIDe1g5k/Ayk9EbJ"
	@"cTesQ5KvzRyODVDwkMCOZ3cBAXStoCp9RYz3/80338w9PT0VWWyPSANgJvv77rsPmzZtGpVMRY7qp0rflylPXGsyeYhSCo9v"
	@"M/IyyCFWEDwitGV24eBP7o9zbjwlm/OiSHibgA7Vk5Kwd80+PPChlajvmx4myhkq0K2AnaDgSQwiocfvgNDpd0EtTuGU7x+J"
	@"dz5yIQ7+P0uAJMUFgTIQUp/btKgRV9x2AQ770kLsU3uAAJBChK0czW+zwLUVdOrwQGLrk7sAVPdYZswAmzZtwr333hvtGwkj"
	@"EgCMNPk///M/0T634poqGC0QQUFBEZe98hrk7Z+1KkTRBCYBj632NCaAQipl+7IjUfVXCvve5a9S85fWLQk7OVJoGhjUtlj7"
	@"hr5XKe2PvOtLHANi0RZ59pdaO2Bk37VlNirhOhQ+BOa4RsJOrKSVAQwlCFIksDe9Fwd9ah7O+N6J2uxSIG0zIxtLEYTFhrY/"
	@"tANPfv5FtNIMneuK9XdEMM8ttxzz4AszB2AEAKl4mmMW4V1Jmykkw1cB2oO9oGN8nHHTkXj7AxdgyTsXaq15oFMii2Kpj4kg"
	@"wrocymcccMl8XLXiPLRcXoN9mTZtLoE2qZgnZZ2s22RU+ZHnvzWvFCghzWQSPQXZ70hRTO1PljlACkLv5hT2PNeuzy+Sd2C8"
	@"yDenmjl3pE6awxIATDICIQRee+01PPjggwDgnP8cFYdzNr2vdBPAVCYWtoecf3P3FzOjjMFznixfYb5npe30jISU6Eh14JAv"
	@"H4CTv30slNI570GWUJtnQFeB9pp/5Rev46V/W4+WxHQo9ou0wkyCpT3V3HoHgDZfCCERBArdfifqzxY4908n4erlF2PhRftD"
	@"KaXbH2oESBKEFOFGEAQopf0qjvr0oTj/jyfBX9KDvkwvpPRKaNrgA0w7K7W4VIqRRBK7n92Dgd0DOqNllS9cTcj9ihUr+LXX"
	@"XovKBg+XYWsAbOe/VCoFz/OG3QjHRGb0Xxg30Q+PvHH7ebQu7tkWY+j8BjYFlO9h2mQF6Ql0pNpx5NcOxHFfOxoq0CnUi47E"
	@"zFAKICmw8h+ex857O9HgNcFXQXjtQXdDXGc2BIU05KRABEiSyKR9dKb3YdoFNbj8/rNw1Z/Ow/5nz9F9J9DmChWocGMoxZhx"
	@"RAsu/t1ZOOFHS9Fd145AISzhW8qYMdJxZejPzqQgkcDWh3brHeOUDKlcTH2A0O9uRAIADUeaMuekUikce+yxWLduHY9UEnFM"
	@"LIgEmBUuveMszLq6Ef2ZfkgRT4BjTyrlqmUZocQPk2gmTxvCRB5MALGI7Y+w26QqJawUGq2L9P/IKdlqZ67as5Tr5D0+/+eK"
	@"P39R5Ehzxfz3Hcn3GLt+jimkujDfS77pO/eY7LPinP0i/JC5ToqCjWqfIRTBZ8bMxGw8/dk1WPWjtfCSCfjpTNEWkiBAMeoO"
	@"qMe7VlyG4OAe+IEPEgLCeqDZqIBcLcDQ/SrfdxSbIxQAj9CIeiDjoe3hdux8qA1t6zsR9Ct4tRLNi5sw79TZaD1/GrglhZ50"
	@"LzzpwbZ3lKO6NtEVpKz3zrYXqZz3SA8IsD97JCQZOw0DLBj1HU2464xHsO/VjjAxUXVrAABEq/6DDjoIL730EtXV1QEYnjlg"
	@"WMt2o/5/6qmnsG7dusgk4HA4yqGQAFDuuROD6pv0xwdBOjqgQ+3DWf92Ivr29GPd79+AkKST8RTAZOvre6sPD1z/OK665xx0"
	@"1e2LTf4jQYdA5le9R1kmpQ6z6w16wRKYflEtZl60BB4SAKT2eUAGaaTQz93gjII3zCp+Jvtl+RjvC/taFDmaEAOsFGplLfY+"
	@"1YN9r3XozzgBJn8gGw2wYcMGPPbYY7jkkksQBMOr9DhsE4Ap/AOg6ktMOkYT89K40b18ct0by6GQsrl6ceYGDRMASWAotMvd"
	@"uOinp2POGbNLShusj5HY+eguPPePr6BVzETAlfO9Kim0FnoVKiEwEKTRFXSjU3Wgk/ehPdiLDr8LfZmMTp8spHYoGNPSg4Pf"
	@"CRahtjBSzRASSGLTn9+CCdmcSJg59ze/+Q2A4TsDlv2xTex/R0cHli1bBjjnvymKUXWyzoBmUpUCMLUAbG9qe38pCGF7SOe3"
	@"w5oc/7b6fxAFvIVtyvceV3m3YoNndOlYkpl8k7gytcqQdyCLrl9YeMiaRezPpe8jmEPTg95sj+iRUO4zLFcQYIi8W6XaU1iY"
	@"ynqPM6nsZh1tf4vK1FPQv0RllE3tBtP/iQMIMDIqjZ7mfbjif89G05JGnYXPCrPL7xSoc8Ov+re1ePOPu9Aop8Vzw4elgYtl"
	@"tDd9zF4nD4qsiRIc8SBHQV0SmSEEQYaOjIIZHhE8SZC2ip6NV78AMemyvBzvu8TZRGDRX8yYQgwT+Egm0YKdUCs8gcKoBI41"
	@"Xm86f5DuNQAgpESwQ2LT8rf0PZhj33W1Y77vBx54gHft2jXs6rtlf1Jz4+XLl2P79u2RJOLy/09dQuWgFVo0+JhC+8eLXAe5"
	@"yb8yzYmnqHBsZLU9w/LbMwKNSq60wVm7OQNFB2ZJAik/BSxJ49JfnwVvuhfWBAgvVeBcZgYpwkOffwr+BoGaRM2ohF4P9+sk"
	@"wdmNENZL0IKHKHDVseo6KgCSohZb79mFvi39ofp/jG5eAYxJRkqJ3bt345577gGAYRUIKlsAMEUJbrnllqgxDoehUHcYSTcZ"
	@"iaK8FKpt8hod7NVN5T9wtT3DMRUAcs7NnUuKXZFJq/27/R60nFWLC350GliwVTyowHms/QH6t/bj4c88jYbUNH2nSsoAlfo+"
	@"TW5qUoDI5gvJvfTQ97K/n6EOLvx3lgpeugav/n6D3lH9C/5B2BqZP//5zwCyc3M5lHWGcf5788038eCDD4KIXOrfKYtRyYXq"
	@"UVZhak1EseUkdJ1x42CTrxywndfdMs/FBrLCiV9UtNkUKhlcCiPRCIwsEU3WxBGlMI2JPgSdhSXcCqor7cYPPkZ/JruhQ6s9"
	@"458r//GlJc8ZvBUj9j1Y6txiZguCLnFcyj3i32/2OUcqZV2DNtpKTkAUXleEiawEkU5kExCgYrltoJjhQ4GkQKffiQOvm4MT"
	@"/+6IsIKgh2LfSxAoCCmw5b6tWPvDjZgmW+Arpb0MKTTvsDFP5bwj4X9FcwpGz7+0F0HF3pns87TV+0CooifWpgXr/Y/OD2WF"
	@"3ERWAIcmGPNuWCZAFjrhT/jlMQR0HeB4UiRWjBrpoe2xdux8bA+IoDMc6k8A5DE1VivGGfCRRx7hTZs2DcsMULYAAADLli1D"
	@"Z2dnlIvYZf5zjCYjWZvFrlNlq9TSyH56WyQoevx4pz50FKDIqhSAEAnsU+048e8Px6LLFkAFPoQs/j0qpUCC8NQ3X8C+J/tR"
	@"n6gFq2JJgsYH88lLFf4Io6NdVqRQFzTh1V9thEopnYhpgmHmW6VUVItnuGaAsj69sfffcccdUUMcjpFQcDKm+DGVmLirIS3w"
	@"SBhcKy3/Ufl/dowvQ4iwoZ8cgdCX7MYlPz0dTQc2ggPWzm3FLgvA7/Xx8BeeQqK7DiARad2jy1dJV7C1H8Uwwm4l0av/GnS+"
	@"kMam27dMivB1MwebObnciLySBQA79vCJJ56I1P9OCJiq2PrOAo5KStski73I9sQeFa0pqmLN73Vf6Bi7bGihaxbb8rehfIZW"
	@"f+eq9S3v83AjMirQ3AgEGwliAaF0fvdcr3UO70WcL3qiUBvs76m0qIdCz8C+1lDnDvWd5B6jVb9Ucr6nQt8lhQ8qd2yLmwaK"
	@"XBda/a8z7+sNYFAU+ZFzzfCezAGYgAGVgb9wABf9x+ngGmj/mSKqH50fQKDtqTa89K/rMU20gpXS3vYQEKy3eF59hFlvS+/Q"
	@"xOZdIwilPfqNCYGZw27BgFLa457DBEisc/6HWnz9Udj67Agr/BqhJRSGBgsJpoSvyHVpjbZ4wGFokmQd96IIaEAD1v7kNQR9"
	@"gQ79m+DTlxFgVq5cyW+88UbZQk3pAkBoZ12+fDl6e3srUorQMfEZajAcrnlInzfcVlWeiWk+sChBgqmUqWUsiQsTHG0TFQZD"
	@"kC7NO+uSJpzwhSN17L+gol+MUgwhJJ7/tzXoeLoPdYlaDKkMzhFyynlPh6pHmO+MMcHq4tGnIYAVUCuT6HwuhfV/2jRhsv4N"
	@"BTPD8zz09vbivvvuA1BeauCSBQAROlQ59b9jMENapcum2rrXRBUAcvMATKzpfWji38vk+IwMhhQCHUEHjvrKQZh18gyogIuW"
	@"4SXWgo/qCbDy755F7cA0HXZX6Q4bTa4c+7cooXA21GVH0lRzqu1MHClOWLezPmjC899/GUF3EIbSTYyY/6HINQOUEw1Q0pG2"
	@"9//KlSsBwHn/O0IIEiIsbco6yNZshdTvVnRAqd7akaqfZLTF1dSWt7b9t7BiWW6p2ZI+maWyHrSqiCisui9vy/nM1r2yA5l5"
	@"XkOPlLrNIu8Wx3pu1r1M8RoKP3hJ3u8ltMmcZ/9b7Hg9Rheb+OyNog3IquIrRSHTwKB2I0wIZNqQIyAbU1fsX45ry5j01Jpq"
	@"7sXZPz4R3nQZyw+Q754cRgVsf2gXXv35ZjSJafCVH6m/I528ic0X0BXwTLuiJEWkJ2xFoCCcTZUuq0tKC+cKHJoR8mn4BFQY"
	@"TcGA7kOCo4SAZrIf9K81eZsZnIggTY4RwZEZLGYVMWYxO1GTyFYQUUqh0WvArmX7sPHWNyGEUZNPHI//Ypi5+KmnnuK33nqr"
	@"rAqBJQsAALBixQr09PTA8zynAXDE0CGAFewTpKX2QXbYEqJOCp1TLvls1eOvACjsc5FL4dXx+K+Us/bkwtoVXQxq/J/4WBGt"
	@"YsP+SoKQyqQx7aQanP6NE3Ts/xCrO1Y6a9/T33kRAxsUEl5ihGM1Ffg5792LHjNcc8OIYL3gkF1JPPnNVYAJ+ZtE05dJCtTd"
	@"3Y0VK1ZE+0qhJAHAdLp77rnHJf5x5MBQUOM8nQzNsMwQuRNSGavd0aP09y8+zZcgAERLbnOP0XvX7cnfkR9mhic8dAXdOOIz"
	@"S7Dk7QvC/ABDTLICGNgxgGf+aTUaeRp4RKvccjt85b9Qu4+U0xoCECiFJtmEV360GXte2AfhCahJYPsvxF133QVgaN8sw5AC"
	@"gJE6d+3ahUceeQTM7HL/O7KvuVBgBDCJUnLRCYKC2CpPMeutyOtsEqjojpxVlevkIWrQFmsbD99TPX4dWElMbKXjEG7ZiJsM"
	@"os9bTCrPaWjozw7ENnM//doSxZPNRPUYWK8EEUVh8KDjouMtMw2LQG+UTUiU+x0Vep7lRwSEzy/nBPs6lsa6bExiGUXImptK"
	@"HBQr9xkxpMmAw7z9WpWdp50ESEh0JzpxzvdPRM2sJMCAkFSwG3IACCmw7g8bseeRLtTL+jA3QDZhjvHGz9cyJkaUcx+MKE9u"
	@"6KIfEx9NYqqYPT3/A7JNDEPJCbaAaBIEKdaJfrImMEaxBE0BKySTCfSszuD5768GESEIJr7K38b0F6Olf+yxx3j37t0lJwUa"
	@"UgAwk/2jjzyKtra2YRcdcEw9RqefjFffK02FzgyoQA3aTCbEfH9TgYJSQXYLihxXYDPXzt6Do40DzmZiNLJEoY/BCpwnMToh"
	@"HMDzTVIjeZ7FohKmcIIxsp4zCSDtp5FYInDq3x5bXJAEAGM6SzOe+n+rkMzU6UnU9jHQksnof5AcYmGDw7xCSYQCTsPANDzx"
	@"5eeRac+UYz2bMNgmUSkl9uzZg0cffRRAadEA3lAHmBf93vvurdCL73CUR7bHcc7esXybC93LtnsyPE8giVpY66fQvU7/3X57"
	@"RCR/512HRT/lP9tU9TMaA13ZLYAKVb46BpzDv+j2qPCYAMZjg0NnLkSpmhEWb5HhD9m2GF1MZZ567neZ/wg32gCCGRASHaoT"
	@"h31yEdbfsRnbH9sNkoVD2Vjp0MHtD+3Cplt3Yv//04rudHes3HDpa+HKfQtZHcJIrlAYrTUgBIGPGYmZWP2vG7Bt+Q4IKaAm"
	@"2eo/FzM3L1u2DNdcc01J5xQVAIxU0dvbi4ceegisGXlLHZMAM8UJCIRe90TWpBa+qkRDqkGHvJO1ImVhMl2xlSmEgVznKOOF"
	@"zUNPNCW2osB+oyYleNJDZiNj2wM7oaJlNgASUYVYCrKqTSHD9VD0P/NMzefV+k8ChT9aAxiZ+TmrTjUTuP4zAQmC1yiRqPP0"
	@"Vp9ATV0Coj4Br06A6giiniBqBFgGyMgMfCgg/L9J9CXD0rIi/E+rZTkacAKlEK/2ZH8XhQZdow6Oq9RzFQKMwX2n2PG5dyDr"
	@"GIY2B5ivxb6O4Oy9iiYIqjQiq1IvDAFQIMXoq+vB6d86Gn+6dAWQCv9c6GQiUAA8/a0XccCll0FO742kKnPKoF4dmgdAYaUA"
	@"0nkJjNe/fqZxkVyr9HO+Z3OP3BsopV9XohwNhNVnSEcpKACk8nzZpHKEYfu2Ws1fn2jA3sf78Oy3XoQQEkpNfrO1WfE//PDD"
	@"3NPTQ42Njbo/F1m0FxUATK7hZ599Fm+++eakSJ3oqCxcZIJV0LZEGuFiPfdUk8GMYDRSxeIP7LX46K0nlVLwPIHel9J45OPP"
	@"j9p9ho0ARFJAeh5krYCoFxB1AslpHuqba1HXUovkvCSaFzRh2oIGJBYmUbcgiZqZAkmZBKCQRgo+FAI/gH7+UgsiI1zTFWIs"
	@"HAR1V9J9w9jhq3WRI4RAv9+P5rObccRfL8Xan67TCW0KtFeFYYFdr3Zh9c9fx1F/uxg96U4teGYlzzwMfmEj+z3GxXJQMkox"
	@"vAQhsbsWD318BVSvghRi0qn+82Gy9b755ptYs2YNTjvtNB0VUiR/xJAaAEBn/zMZh3y/+gpNOMYTDp0AEXruxP5UEU19bMWX"
	@"5+9a1V24fZrRTfhhtOXSkyBJ2lcmFExMjLduq716stT8lDUHFBaq8g/K0Yo210jAWQ0BA0Ca4Q9k4PeYU7QGZx86Bn+gJkLD"
	@"nHo0L2nC3MNmY+YJ09F6bBMaFjUi0eghhX4MoB8Z5YfV1ETxnPXjTKldsLrNxFro6uZuHPOlg7Hhts1I7UqHWrbCpgAiwtof"
	@"voqD33cA5P4eWGUwnPeh8Lc7Ok+s3N7ErM1YTelWrPj0M2h/uQPCk6HAOjWQUsL3faxYsQKnnXYaFKuYVjaXggKAUf8rpfCX"
	@"v/wFQHkpBh2Tm6wKUYCRVcvbJkltPh5edgDbthmLBWft0U4oXi/dTI4CFJUpHk204j7rdGfXyYj52BVoCRdM3FpMtMnjhJjv"
	@"QKH17GyM+AAQqQY5Ut9T+KzADO5m9Hb3ond9L7bdvxMAIKdJtCyajpknzMDcM2ZizmmtmHZwE4JkgBR64QcBOIDWCggBIbL6"
	@"/cGqfCsBTazRytovrM+U9UMoZcKJ1P6szUPMKqupCPtN1jxgraJNZAQKmwPsxFBDtgO6L2rHPUvTYNpn9/NQioxU36H0qKzx"
	@"W0jADwI0LpE47guH48mvrIKQhEIabmZdJ2Bg+wBe/8lmHP3dpejiDnj2pGC1QT+OrLZMITTBDUogZT6fyr6HJQqARqA36wUm"
	@"Aiwzn4BOOAQC2A4BKfDMOYwmCZSP5mQLVn39dWy69a3Q7j91Jn8g+46tWLECX//614csDlRUABBCYOPGjVi9enW4q3plY8dk"
	@"Jr4ijvphCQOOtr2bwXcUtQDmPlX2jug2wTwIABT5DuQ6kMUECspOSDptKhB0BWhbvQ9tq/fhtf9ej5rWJFqPbcb+58zDggv3"
	@"Q8sJTfBrfAwgBT/wgYCMC0gU0pnPpl8ShVMxDv0Mhvmd6EREDPMIR05WsDDXH/r4HK0PAx5JdAXdWPqRhXjt5k1oX9VR1MnN"
	@"2IHX/uo1HPLRJUgsTkCpsBhOlVKOJkaAEKgAzYlmbP7VLjz/3TWQQkTFyKYSZpH+0ksv8datW2n//fePMvnmo2AXsNILor+/"
	@"3xX/cRRgLPrE4JS5nLMVgm1nvDGgKt8QLvhL0XNYhdoMX4GVXulJIeBJD1JKpPalseMvu/HsP7yIP1+0HHdf8Bheu2EbeH0N"
	@"WmQrkp4HH0EY5mhMEqEwMKwPMdS3Xezc0q5uBDgdWhVqcUYS/RSu/mNZ8Eo+d/AuFTp/ImCgOYNTvn40QleMgpiIgNSeNF79"
	@"2RtooEatEanKzqop3jSKmQUzykdTYho6HujBw59bCaEIilUJ4ZKTD7Nwb29vxzPPPBPtK0RBAcB0+AceeKDCTXRMBiK3L5Pt"
	@"JM8QpBecgwdPwSNxx8tWfCslLbBprRk0KuFYFksII0I9ptDCRkBG5Vi9g8+w4uvDr1kxI1CBdjgSBCEFpCeAPmDnE2146isv"
	@"4PbTl+OJD76E7vsyqO+fjtpkQ9ZOzdprnAuWM84SL8dsEsDEv8DcdM15v+Ow7bpkbXbTURODJ2cOE/OIsLhs7jHlTJz5Vvt2"
	@"kiJYSYpiRWxMvv48y3RFAHkC/UEfFr9tLhZfuQBBoHRyoAJvVqAUiIBXfv06+jdm4EkBBIF+j+0y06Rr8pJQug2mFoOVlYmt"
	@"nPuF6n0UxDo+yisRPtOoJgIQlQOOvePh988QAOvzAj9Ao1ePvqcyuPeDj4F7WD/H6n39Rh3T1x5++OEhj80rABj7/8DAAJ56"
	@"6qlw1xR+oo7hQVqtnC+MizHEoB0/w9qGJn6/kawcS4WykQnV6wdXEeIDMsLEQ6yjDKSAlALpthRe+d/1uP2yv2D5ZU9i901d"
	@"aPFb0OA16olv0FgyFt/RZCL0JVAJ9Mp+nPDFI0E1xtOzoKFc1xbYlcKrP1+PemqCTwzzX8l3HoN5gIfoC7q2ECHwGbXJWmSe"
	@"B5b9n4fQv2OgaG6EqYL5jh5//HHOZDJF60cUFAAAYN1r6/DGG2/E9jkcI8VM/mWegUGDQlXW6K2mtowhRhhQDBICnhSQJLDz"
	@"8d24//2P4q4LHsXuP/dgOpqR9BIIAj/ySag2AaD6v0H9zIQE+vx+tJxRhyVXLYBSHEv0kwsrvTp87aaNSG3zkZQeqEony/zN"
	@"yu70gwxqkrVQq5O4+9pH0LOpT1fBC6rz84wlxnz/yiuv4I033gidUPNr2vL2FnOBlU+uhO/7zv7vKErkWJ4zctr5uXPV/uUV"
	@"1rF9ADisB8BxvaF9bXsZLkS4yYoW89FxCMYn3az8q9irahSwtQGxNLPMCBQjYBWVft72xE7c9a4VuP+KJ9HziML0ZAvIg/bS"
	@"ttTC0lqtlFKBkTj/VlL7Q415rDx1WH42t4RvJYj8H0wbFUfvxSCrhUJURyNfTQQiQsAMQoAe0Ylj/+9hkHVhHy/QdOMM2P9W"
	@"P9784w7UUyMUI552mKwcASq7VSotc25ficQ/26QW1izQ7jvZWgM6o2WAIJNCIlmDzFqBZdc8hO43eqwSvw5AhwOmUqnID6CQ"
	@"g2jREeuJJ54AUIq3qsNRHFvtXy5EJu1t4QGomD+A3l/+fQu3hya9qn+4DBIGQls7SQIJgTfv24bbL34Az37mddTtakFjsgmB"
	@"UpEyQMUyl43uoiNKbT5GaxvjX1BJSBBSfhqtpzRgydsWalt/sWqB4Ydd+9+vQ3VJQFJF343hMjjN/ODPQBAI/AANtY0InpW4"
	@"5x0Po2t9tw6DrFJNxnhh3Gwfe+yx2O+5DBIATMKfgYEBPPfccwDATrJyjJThTv6AHfvN8b1lmQAqN0C4ub98OOAwJp3AaYXV"
	@"P34Ft523HHvv7EernAkm7ag2lprGQt/jaBojRuO6kiUGvD4c9fGDIZKiqA088hJf3YFty/aglmrH1WZepKX6/5YsmFFpNNY0"
	@"Ye/dfbjrbSvQs6EHUoowEZXDxqj8n376ac5kMpBe/nwAeQUAAFi/fj02bdoU2+dwGEyPYMXaV7pIDnUgPkfb83ZpalsCkYAg"
	@"AY62+MkxL2IOog1KRSWEAb3SECNcvkcWa4q/GwIinrvcEYfDREkEyIREx6tduPOdD+C5L76Kpq7pEEIi7WcQwPQXRhQpEPM2"
	@"N8+8cERASc2xIwGssryqhOtE5oMR9qVYqehI5Q4wZcUQSxOv/xeQyRYEABCeRL+fwowzm7Dwsv2hcx8VWPNxeG0GXr5pPWpU"
	@"IwRxzMxgzBK2tz+xKLCFx+e+v3ajmWCKVdmmhqwzaY5ZgDiKQBDEYPYBEWBGYhY2/mgP7nn3IxjYkQIJnfffzU6DMc/y9ddf"
	@"x4YNGwDkT+Q3WAAIpcEXXngB6XTa2f8djiJQGMZk0u5WczrcqoGBIBPoMEIl8MK/rcG9lz0G76VatNRM1xkFx1HPUnp46Xih"
	@"n42tNhcgpGQfjvrowYCn+yMXKN3MSs/w2/+yE/ue6URSJkakBRjNfAIq8FHjJTG9fwae/PRaPPrZp0ED+j2b6t7+xTCRfKlU"
	@"CqtWrYr25TLYByDsK87+75gcjG3/dQJA6bBiKOiCNTtW7safL1mOtj/2YGaiGWxy20aaAEcxpBBIqRRmnt+EuWfNjswteQk1"
	@"BKo/wLrfb0QdGsPqlcOjFI1L1uWvxGsqRqAUpnnTgFeTWHb1Y1jzH6/piV+wm/xLwMzdjz/+OIASBAAjNQR+4Oz/jqJkTXNh"
	@"rr0hVKYj8da2w8QkKEorq6+h1ftEWXVxNmts6FEcbnou4ZIzhGk1b7iCKpbwJDQrKNjXdoJAUSzXdxUAQkoM7Erhrr96GOv/"
	@"YwemedMRsK+z6IXHZSNJrN5nefKL8HsYrge/dswvYpW21P5GQz+UlsB4/he9ZvSzSa6T45mPnPfF5OqP2QZYp9OvVTj6o4cA"
	@"BAiFgpoMM4Fuvm0bUjsJ0kuC7boNisOXWgx6sdnkD6AgSmpkku+YfBhhdXCwUHq/Qrx8d645IHxaigHlKySlh9lyP2z9TTv+"
	@"dOED2P6XnRBSRCYbx9CYuXv16tVs5vZcBgkAALDlrS1Yt25dbJ/DUS1kBzUjnBIUcR4hhK1/R0eQNW1Rof24qvOrVjEqYJCQ"
	@"oAzh4U8/hZf+8Q00es0IOD3IS11Pijlq8LF67CVM+uOBDvET6OU+LLxiLmYc34pAcV6NlFGqCCHRs6UH2x7YhXo0INCOBVEB"
	@"o/wBioPvm30f2Xo+nPdULSRQuGUTSpHK1jJoTEyD3FyPh//6Wdz/gcfQv30gLHgUvsPV9/irEtNPX3nlFezauSvyu7DJKwCs"
	@"XbMWfX06sUI1dnaHQ2OttnnwuKDHnzGqBTCGc9BkxDiJMTGkEHj+m2vw/JfWoxEz4SMTFouLr/9zf57KMAAQgwMFNPk47K+W"
	@"RE53+Y61hdUNt22BxzUxB0uKHT18Cn4/1mUDpRCQj/pEPZozM7DpP9twy9n34ZX/2aDNGOTC/IaDyfvQ3t6O1WtWAxjsCJhX"
	@"AHjxxRf1H4ukEHRMbTjPz6O1+FUksluUTx7IphHRXsoi9Ew2baFQHRmpKVHecKbVvGH4muXtnNdJjHWuAiFkdonlKAxbGxQY"
	@"OmKDwwRCQgis+f4reOEL69CE2fDDgkJg1t9lmKM+uoz1/TIhaw7IdYAr4L1fih17OP07n1lhkCnBur5JEASrTkH0+XLaGKni"
	@"wz7O0FkYu7gLB75jLmrmJPWq2ZhQrP84XA1KEtj66DZ0vdqPGqoDRw+Xwgbp2gD6P8qm6SWtcRiUREhAR+yE5jnBBIpqDMSF"
	@"cfP56rxazKTZ2HdbP+6+4GE8/InH0f9Wf1jhMLQruNdpWBi1/9NPPw1gsPYqNsObl2LVi4W9Bh2OUqlUpl7XD6cYrOOYhZRY"
	@"+6NX8dJX12FmcgYU++AJlG2xkv2/1KgEBhD4BLmQsOSK+QCKOKYyQFLA3+tj821bUYs6BIqhQKHQkv9++SILimIdz6yzPzIU"
	@"kjKJJtGCnr8o3H/VStz9zhXY8cQuSClAggpmr3OUjukzL7zwAoDBi3phHyilRH9/P15++eVwlxt4HQ7HOMBaXSk9gZf+dS1e"
	@"//c30ZKYAV/5Wae48W5jVcIQSiFF/Tjkr5aAEgQEKPiwTMKY1+/aCL83AHsKjEKx9cOfD1gxgiBAIAPUJxpRn5qOjntSeOgd"
	@"z+K2S+/D5nve0tkiZRjb71T+FcHyA+B8Zn3PPpCIsHnzZmzevDl2ssNRCJ0TH2G51vhqp5ImgWzu8FJWBSKWaEifV+TaJbTZ"
	@"HKOAvONg5N8cKMvI6hgZDMUE6Uk88tVn0bBgOua8oxmdfidqSILBCApObAVWr2yuzAW/91L7rXGWi+V+siauivV/zq/1oJgJ"
	@"SmQd8ASQCnzMOL0Fc0+dje2P7YIUIrKj63LHlP2ZgH0vtGPP0+1oOl9A+cGgaJeo/DcUBMvo5Qosj37j/Kc/t4BiBWYF4RGS"
	@"sg4JWYP0tgBv3rML6/57E3Y+uTt7fUkuo98oYOb1N998E5s3b8bhhx8e7QNyNAAAsHbtWqTTaecA6CiJqZgmIq/6MwxlciuX"
	@"ChJOKgoMpIAHPvowel/wUePVI6MUFEuMp6SlXUTiNu1SIJSpQi8TJoADRlCTwcHXLI7uaj+qyKwQRgpwhvHWA9tQh4a8OQFi"
	@"JbwjT37zR71RQOAg1CpIQp1Xh+ZEKxr6W9H7F4XnPvsqbjvrQTzy0aex88ndevEgpf6e3eQ/KpjUz6lUCmvWrAEQdwQcJACs"
	@"Xq29BZ0DoKMayW9XLTyYlp9zoMi9hzxCr3gclYUVgzxCui2D5R96DHJnDVgCAXyMt3fYcO5e9tRfdplDQJBAP/dh/iWzUdNa"
	@"gyAICh8eXnb7A3vAPXo1jpzJXWfY0LkGAqXgqwCZwEegfARS5y6oSdRgemI6mr2ZSOypR9cDKbz01c24/ZyH8OdL7sPqH72G"
	@"3k19kGH1RQZrO7+b+0cVI2yaud0mMgGYCd84C7jVv6MUSOQvMlEqpsSpWV1E1+VCDlSFBFMrcImC6BpkqU8LOWPlmi7yYauU"
	@"C70ZXMR66hgGoTaFiMA+Q3oC+17qwBOffx7n/vZ4dGAviBNhSFvOuZYK2w7KsMc140dAYRKnkUIUX2UXKGofb0+ev+n67XY7"
	@"SxQZwsgCVgxBAoGfQeMSD/PPmY2Nt72lQ1XztSl8Dntfakfny32oPyWBDPnZz0P6rSMAEhIMQCKBBKT+vV8g2Am0b+zE3rW7"
	@"sPPpvdj59C70bOyzmkYgqe+vFGPot8lRaV555RUA8cW9B2TVBAMDA6ZwgHMAdJRGBfpJNvrYuqy10i9t4VPAbWkMNcQEpzkb"
	@"DcxYFAQMIQXe+P1mzD9rNhZ/cia6M71ISE/XYpgg9qhs0ZvRaS8J0pooBaRqBrDg6nlaACjk3wI9/itfYefD7TjhlMPQo7oB"
	@"hA6EGUaQYnA/kOpII7NLoX9rL9q3tKNzQw/2vd6Bvk0D6N3TF8u3JUiXgNa+AAwurIRwjCJWYSDOZDKUSCQiP4BIACAibNu2"
	@"Ddu2bRvXxjomGiMXAPJdofyJ22QtyxNzbY4YdZlWTEmfiDGDAVYKRISn//5FzD3zIiSPTsDPBBBy4gheo+0jqh3ydKa/AU5h"
	@"/nmzUb+oDn2b+wtI29logFX/thab7n1Lh+oFDM4wggGFYEAhM5BBqicF1aMAP899BYE8YV0UUIECu1X+uGJs/lu3bsW2rduw"
	@"aPGiwQIAAGzYsAG9vb26HkARm5HDYcYRBmK1AKI05QjV+0NkyDMT9CBVKGf/LTyJ59rbdavsY4qp/e1jhhIO7NWasI5VoVOU"
	@"TgQkwpoE2bY4KgszQAJI7Uvjya+8iItvPxWdsg2kRMwjlSzbUlybaQsKapAjX9ntyWrJw0S6pp3F6xkWum92f8yWEDnhiVhE"
	@"QH6hhwH9kAhAOkD9wiQWXDQPr/38DV2zosjnHdg9gJ27B4q0XBcSglVoiMM0nMwM9q0iTmxamW3nSIoOOYaPlBJdXV1Yv2F9"
	@"JAAAYQ+ycwY7HBOX4gO5bVYYSZKW3IGbKNxG2bvboWHFkFJgy/3bsOG/t6Ih0YQgR79cbjnfcvuDLfDGhMky71vkDtZW5pl2"
	@"nDdJ+Ejj4MuWaGF8qMtRuJLPsxlJh6GjB1Sg9Ao/CKvz2dd2sm/VYIf9vfrqq9E+IEeEfO2118a4aQ7H+DAiAQD5xjc38Y8V"
	@"hOyg9vT/ewn+RobneTGnuzGffyp+Q7K2ESAJKaQx87QmNOxfF5sM8sJawMq3DVMecVQRuXO8sMsEhtKB+4odQ2IrunUiILtc"
	@"a+lD18jGFHuQFNZmHcGDt0FtKEEQiHkYCIrqC5i/MAgB4OKZxwAGoML49f6tA1h1wzo0UiN8TkN7mqki5XqVtWUpN9LOPtas"
	@"+inHw740ITN/v7U1AFE55EETd4HPgvhbEQRp0Bwf806bE15oZP4SrMozmyjrP8f4YDsCAtkaAQLQ9s2urq4oA2BuxSCHY2hG"
	@"b+Ire3CmEa+bhiReApXBPHJ7sqM8lFIgIfDa/25C+8o+1CZro2x3Zeern6QEpGP3ffiYd8lsAIBw4/uUw4xLW7ZsQSqVijI3"
	@"CvOHrVu3Yvfu3cWu4XBMCGgUp//BV47cIDHYKdExqrD+roO+AM/e8Arqg0YgTEvhpn6NLgkskUIK+501DTUzkgh0zOR4N80x"
	@"hph5fseOHdixY0e0LxIA3nzzTaRSKZcC2FESkbczTFjT4AHFlODNXblXrEpa7DoKRAxBHJUOZiqUQ70000DsXqENVOSolXWl"
	@"UgprIigwOSFgTFEBSBC23LUVex7qQYNsHJSNkSGirVwiNX+JjqNRGWLEy+QW+QDIp8bPbUNUJrhcwtrDfkahaXEjZp80U19z"
	@"4kRNOiqA8f3o6enBli1bon2RAGDU/y6RiWPikN9Tejzl10HZ4ByjSjRtBsCqf38ZtUFd4fK3UxUCSBHYY8w9Z7bZ5ZhimLl9"
	@"06ZNAEIBwPxx48aN49Mqh2PYFHOgGh+c3XmMCdPbCiGw5YFt2P1QJ+pEvXbGdIrMCCEEUkjhgNP3AyXD4juuq04pzNgUZvsF"
	@"AIjcnU797ygFtn6gsFgoI6sejfKsY7DKtFIFeuLX0dnPFAPEKruZOOYSJ+ZCal6zT1GBSZ4AhszGSzvGhrAPkSBwCnjhx68g"
	@"EdQjEIFVQnp4AXV2PyjVXKSYoUylPWsz7cj15C/tXbAF3UImA5Wz6TfSRK6wIKTgY9pRDWg6qF6b5lw/nVKYfmgW+0QEIYSA"
	@"UsrYBVwNAEd5RIOI6zcCura6exRjTxDoiIAt921D2+PtqJHJqotmyhclUqnkVCWRUaAWxsxjWgE4bdVUZfPmzTqaWQitAejs"
	@"7Iw8Ax0Ox3BxmVLGDWaQAFRK4eX/fgNJVVeVDpm5vWPUJ31DmAUwgI/9T5qbty2OyY0RPrdv347e3l6tAQCAtrY2tLW1xQ5y"
	@"OIph5zy3yTUF5EOYpEEldrVig2R2v504RUSbaWOp/bqQSjbywg636BircQoCgQ6JcIwDHOgJf/PdW9GzLg3PS4aFaIb2tM/H"
	@"yItHWfcV+SMCSopAgS1aihK3rNGDEL5zRAjgY7+TW0E1BFZw4QBTCDMG2vO9AHRsYCaTiZIDOByjzVjNkTzqvmBRLkRdEMZy"
	@"PnMq1jGGdaGa9N40tty2CzVUB6UIggAitgo1TQ7yx8AUhgSQ4TRqlibQML9ea00m2TNxFMYOBdy2VVf9FQCwc+dOAG7Acowd"
	@"YzXsjFkpUi7ws2PsIWDD7ZuBXgEpK5ZVf4LDIDB8pSBnAjOPaNa7p/ZDmXKYOX7HTm3yjzQA9h8djkpQaHVSrt3T9urPvQOx"
	@"3mLH22Vho/Oy55Z+3/zttRdNgpWuAkAKgG+1pVJV4Ryloq002jzT9uI+dD3bh4TwoJROBqSKfvGFQkqHxu4ncZV+9prMXFQY"
	@"1eeJaIv9DSra4vvLEWx0pA4pgiSJ/U4K8wGMuvOBo5qIBIAdlgCwdevW2B8djlKhyO29evrOeE27hTIiOsYQBkgSkAE23f0W"
	@"alEPxWpck0NF5GSRHHNIZ6zMIIOZJ7ToJg0Sqh2TGTPHm2yAMROAW7E4yqUqhcZxHWTH79YOjfn6Ny/fhqAdgIfx7RNVBBEh"
	@"jTSaDqlHTWtSPxbXZ6cMdu0fIC4AuDfEUTJ2Z1EoIUc6Z7eSrh9Tu0sYR7uhEvVoNazt9T1YtVvM78mOAsiXBCb3nkpYx8F2"
	@"onWj6njBikFCovPVHux5rgsJKjcnQHnmgFzTUHlhfcM3PZQLsdYAKPZRP6cOzYub9f5qFOIdo4IZn3bu3KlzAQRBEFUBdBoA"
	@"x1SnFP+E/MeESym2f3eMF4IY7CtsXbETdairREzf5IAA9hlUT5h2eGO0zzG1aGtrg+/7EN3d3ejo6ADgBACHo1QBwGBrB1xE"
	@"dfUQJT15eDf8ftZ+AW540zDAlMbMI7QfgPNbmTqY96K9vR2dnZ3w9u7di+7u7nFulmOiYWe8FRisNs9FlTnG2As2pqxaPbaQ"
	@"sytXxoRXFbUlfp3y2hBvz+DpXV/bqJZJZ1536tSqIEp6snYfejakkTwqAT8Iinw9WROB6Tv5aliUQr73wK4SKdhKlhUzTYj4"
	@"z2xuWtk+RfDgI4PpBzcAcAu/qUh/fz86Ozoh2tvb0dPTA8B1BMfko1KpVotmIwxDvMYs54BjSJgBIQVUb4B9T3SiFjVQVfD1"
	@"lNdHSu+0pSUF0kcIAtJIY9rCafDqE2DFzgwwRTBzfHd3N9o72iHa2tqiLIAOx2SjYgIAhhpgtQDgXqMqgbKT7bbHdoKQrI5J"
	@"blyFkLAHE0MhQO28BJKzE/pP1fBsHGMCESGdTqO9vR1i79690U6HoyQsc6piRoDKTLIFb8eDy5wCHMvNb5OtA1A5qzxB6WQ/"
	@"pMCxLf7Zs5YC9z6NJ2RJazte3INUexrkAYoJiglcpG/kS/hU8n0R9wuJTGNWPQrFDDDniYjJqVkwhPrfFkrtpEClaAM4AORM"
	@"gaaF2gzgxv+pg/mu29raIPbt2zfOzXFMZPQgM7UHDyIKB152PgBVBIdB7t2betC3Lg1JFMa9j/93xBiByXWkCYVCKYESjOlL"
	@"mqJdjqnF7t27nQDgGDlu8ADsymuOKoF1ARzuZ+x7qQseagBm6zsa3yoBI7IGjNSUEJ7fGuYCcEwdIg3AnjZ4e/bsie10OIYk"
	@"XOgytJJdAhCKAVFaH8oNoxv6eGEdmz+hSyynudUOYdSvRa5fjne3+XewyYNA8EAqKO1ijjHB9NPdq/dgCfbDAPVlp3uW1oH5"
	@"vzc7uU8pMJCVJ0Rc1Mj7S8x8lf8mTFafD/JfU+Rp5+BuLayfAgABWhdN19diAjk31inFvvZ9OgzQ4RgpdljgeGOrR0vRlMYG"
	@"zTKFE0d1Y77/vWs74KUTIA9hHLwpjzPW7eEii60cYYCNWWnwkcNZsMU/rUAGadQuTACeTg5UVS+xY9TZs2cPhEsC5KgE1dp7"
	@"bGeo0tII50/765ighONa5/oepHakIYWw+mqO0924k8d9L18/rIDVQteuVKibl0BymgdVtW+wo9KYuX7fvn0QXV1dQPWO344q"
	@"JeowpIuU2jnxh2I4k6zJu5/bCiazlT655+4vdHyxtgz6HAwwArAwKzb3SlUDzHq1nNqTQtdbvfCQAAIuW8AblkBoRanYUQD5"
	@"old0n6NwQzZRkKB4RIEga/XPoRaDoUhBkQLnCDOFIgIkBBgKyZYkalpqww/pzMBTiYGBARYmC6DTADgcwyfrAugG0WqDhFZx"
	@"713bhQQSYKgqH+8q14digoeNYCjFQCOQnGlyAehMls4fbGrQ09MD4dIAOxyVweVUr07M99L+WhckjLq7GgWAMj0OR4hSDKph"
	@"NO+nQwF1vU3HZMcIhD09PfB6e3vHuTmOiUjkMxwOVpWwmRdywCOiyJZrIgIGtSd2/0I2XTuaYOg2FDwmFkhmQgN0NAQxZzOz"
	@"OMaNfF9x/8YUhBJgAbBIAByMy9eUr59TLHwgV0Cx+3y8dkD2qOxFY66EUY6K0MePlO6/TFBhdEzjrIbsuVWtGXFUkoGBAYiB"
	@"gQEA7ot3VDcUqierAucpOKEwU2bn5m6ke3xIKUYcAVCpFNOlQJzNMDgybMlU918CUDO3ZqQXdkxA+vv7ITKZzHi3w+EoiSqZ"
	@"/lFaslVH9aBFgM5dnUh1piFJQnAwYco3CwBCVaj/Wx6s+ieF2rme/pPrzlMCs9hPp9PwnADgKBur0Aoom1V9pCuUgucrjlSZ"
	@"iguturKqUdtMoBMEVXaytpMORTUACGBIUOTZ7YKqqwVW2mTldymkd2VQd4CEzwwKE/UMR/tZqK8W0ggQZUtZl1s3UukLhAmB"
	@"iostudcl618z5RNTGAWg9SD1M2ujdrluO3XIZDIQSlVLDKxjQjJGy4awfgqGt/oeO92BGzurkFDzrQYCDGzPQMIbt5x3o/W6"
	@"DEfEFSAE8JFs0VEA7KaCKYVSasJowRxVSrmrmZHfqZrV77G0Q+PZEEcOJrStf0caEnL8BIBRvnPJom6YF8NHADGdgMQoNspR"
	@"lfi+D2+8G+GYgFi+RMxAEAZW5ToqVcpBSlgXtS23xHGP6Oz+7EScNQfEG1NIhTucBDFR4hYol029Wgm//v5tKehpWOjVuCkO"
	@"ZNexsNTgJtqFWSEu1BWORiEgTJBlHa8CKAJYAJStGV3YZBAdw+Ex+UJLsv2fkGP2osGCsojMZ2EUAHT9A9EoIGoJKsPOAjCF"
	@"YC5WFNvhGAZj6R1dHJeUx2Gjp7W+3f16UieV7SJm8s/tMtHEqwAqTT9O4X/jCoVtLpbiWJE2i0BB1kkk6pwKYCoiXPifo5JU"
	@"hwBgVmtOAHBozCjXt68PDJldqgsqKCty9P8yxsiqkDuHbi8Ta0GIFWStRLI2qf9QLaG2jlGHiOARkcsB4Bg2JEirH0d54IhK"
	@"+lo6+sLqUwr/pkpStxa97xDnmHQAQgFaLeyXfxPH6BN2m77OARAIgiTsQnsqxwIA6O9VcWTcAgkRXStWcTJXa8CDfoyuRzy4"
	@"T+UrOUxQOYkBjSBC2X1W384xcFk/D+7/5j1iDusB1CRR01CDbvTAMXVwJgDHCDDZ70d/xRBN/tUKj50rpGNkZLoDcJpAJOI9"
	@"NxtmUiKj64zKKEGTVoGEVMwA1QjIejnsazgmLs4E4Bgegwam0etHE6OHVmtkgsMm0+lD9fGggo3lf3vlCQDlmsZKO74CQggz"
	@"RAKQ9W4tOBVxUQCO8iHtURzk+1MJ3vX2wFbK4oVJRGFcpAqdEHd4ynfd4SyU8qln422DNn+wgBMCqpco+1lvCkG/D9FsBZVa"
	@"SYEGY9V94OzKHKw1CEQUmgnC+xTUBRWeYPP1rXi/M1ckxOtZ2H0+v8Mf5QvuJ0Ax6WgBZsgEwZvuNABTEScAOEZGifOdPchV"
	@"ykHQymrucJSE8hlBOhu0afuIGIbqTwwe075XqEhWuefa+4gBCAIpgiCC1xA+B4GiwQOOyQMROQHAMQxYexEDljPUEANTIcen"
	@"km8Z3sf5KDtGgp8KgDSDIMAc5O2IzFy8f9pdfgxMqPb6v2xDRYHohmyVQH1AstEL76GjIpxpePLDzC4KwDEMKDsMDWc1P5Ka"
	@"AbH7caH8/8oyMajsiqcEn9dyP0/MtAEFFu5dqmb8VAZ+fwAPpCc/008URyp9K49UrD+YSAHSM2Te6w9lMsqPviGxABOHGoZs"
	@"X413qZG8PCKKUuTo/zrVUaJWmwAIOQmMHJMa5wTomNRw+L+x6eVOP1HtcAD4qcJFdcZ+PLTD+8Y6f4VlCpHOB2Aq4lw/HZMb"
	@"s8gbgzGVLCctR/VBgPZczZCV5CfL+LhwKsSzB41VJqFsBAGBIL1COQUckxVmdj4AjmHAoeM7wlrlgEkvXrEc+/Fz86v6c6+f"
	@"11lKyKwQUMLqrpRaBmQlPTLrNkUMAe1Ulf2L065VHQHAGQBgCKWDN4QCICj6vhVz3kkw2ldEo8RkfPWLqdJtL7vsytv07Vhe"
	@"oRK7UKF+G99vtYhDPwASoUkj3M3KmYSnCC4ToGPkcM6/DodjzBlZZE25SZAckwEnADhGTLX3Hbt9o6HaZGanM50whFoZynq7"
	@"jwqsQwXHsl+MKFQw+p9jKiGlhJdIJJBKpca7LY4JilIBfARAEfX/yLHV/oWClFXe+4sROAAWNGcYVTGQ9SIHtMq3ygWiqQyF"
	@"SXpMIUBjfQ9EvBqw8bqPkv7k7Dd/i65b9leeTRqVN1EPACIZySuVELLz1Q5gVlCsS1grF70y5RBCQCSTyfFuh2OKMdYVA90C"
	@"3TEkzLrmRJHJ1g4PjO3P6c+lp/AtfNBYTcdGcFVqOFkGHBOZRCIBUVdXByDu2ORwlA7FnIiqkSpummPciKvoGfl/jp+RP9Gv"
	@"LQAYR9jiWgEz+RcTAIoLI8MiVjzIxEHof1WgNRFuFpj8mLm+oaEBXn19/Tg3xzEx0fpJIb2wHPDQZ5ST/z92HrKZy8D5V1e5"
	@"iYAMsTKvFRpPVZ6BmRlgBGAy93ZiR7XBAOABVMPgsJIFcajat6IAbHnWrj1RuPy09TNRVsNfQl2AYlEt+a5QyNZfuG/rE4SC"
	@"TjJktBTwQMxAmABJDfjhfsdUoba2FsIJAI7hYMoADyqrWoCxUvc7HIXQAgBB1IkoBa6Zr0uBxipEv6KwtRmylQwolKr9TL7S"
	@"Xo7JTENDA0RTUxMAZwJwlIHdV8gYAYbuPyMsXe5wjBhZKyHrPQAUapUo3p+LUGo/ry7CyZ9skwcDCD0hSSceVmlXAWiqYOb6"
	@"xsZGeNOmTRvn5jgmImwiqoggCqVVpeygkq/qWqmYUq16KLPVp/b1s6scnVPd2GPtJEL2VYurXnPhSNAxIV4EydocEN0LAhRG"
	@"RDiqCxPunKjxIGvDTIBEWdu9fSwQ7SDSx+ba44UlNMTKAXM27KSw1suebMt7L0pJ+GPDRFEZY4RmNAIARbqgFwESHlSmrGY4"
	@"JgHNzc0QLS0tAEBOA+Aoh7jTVHUt6/MN6qNyn1G+vqNymPEtUZuAVyNK7rOFHQIHK9YnCtoF0WgBGMQENRAKz+PaMsdYYN6F"
	@"1tZW8mbOnDnOzXFMOKzVNrOCgk4fWi3q0VgY1iiM0HpVyIVD/rXX4ujc3FE29uImUetBJI0GYOhzC3niV3sCrGIwm2iG0DTg"
	@"A0G3Cv82vm1zjB2tra3wWltbAUzsDu0YD0IBQAU6AU4eDdJI1P4xFEdRAHFXJdscANgjerYsqxi0byjyqW7J8urmPMdFd6FR"
	@"zDDnGDFeg4Cs1yVwc+tHDAWrkYyR+dX+xjRPRDFTQkk1Kco9xjZVhCYrjwCVJmR6/RI+g2MyYPpBa2srvBkzZoxzcxwTGSc2"
	@"xnFzf3XjTZegGoZiBRQIwRsPct+jSkXNFL1OWLkok84g0+OcAKYaLS0tELNmzRrvdjgmPPmrp01ZnFRUVdgr3/rmOm39HtFq"
	@"vrLkczIsN1tmLMdPCfuZTI4Mgp9OI9NrBIDqeS6O0WXGjBmIfACcCcAxHIitvCcjrAeQ91wClFXGNKvaB8r1oLbJ9aDOl6SI"
	@"csIdzTti74/eG46CqxxVif6eGmc0IkAAVpbVKsdh1KjiTb8wKnr7UrnqdEPh/l8oUmboc+PH2BJBnoRUJhNh2GaF7LtpX4ig"
	@"AFYQkAjSQDqV1ueb8B7HpMX03blz58JraWmBlBJB4BJBOMYXlyzIMdrUz6mJsgACluAHWM4dY92qcii3cVoa0IKBLQCYfwUy"
	@"3QHSvc4EMFVgZtTU1GD27Nk6DNAlA3IMmxznu5GQm1N9LAsGFWxTgSIxQxWOcVQZYUeqPSABEw1v+pcia5Vc9UNguQGI+Y81"
	@"Y72AgN+hwP0misf16cmMnQSopaUF3vTp09HQ0ICOjo7xbZljQqLV3hypSkdCIRWoAOlc+6QTm4zoHmE0Qb58/nY7iFGwRGrB"
	@"0DAQClR3dYwnlvmm4YB6pBGE0SEMYuO/IvJOfWbAVJyNRMmdJkcju+VQuf2LnydCvwIAkHnn9CBUeUhI+Hv7dUqA8PMxFe7j"
	@"jsnB9OnTdSKg6dOnw2QDdBoARzUycYaiCbGEnHqEWQBFvUDD3HqwSYMLxHJalMJETf6Ti/kcEhL9ewYAaJ+IyfDZHIUxc3xz"
	@"czOampogampq4EIBHdUMA1Bi/M0BQxF3FnNDabUgwo7TMLsOyVkSPgK90mW2VspDU8gcNHHRav/enSn9q6BJ9vkcuVhZACGE"
	@"gAcAc/abE/ujwzE0WUUoARBhsp6CR0cq/MH7h4Yt73/7hPKjAKJBn4xnVFxnH5VLzdPObDIiO7uKMBcGQUG4OICqwyRlnDZv"
	@"GrxpHlgpiJjXX1YhoBDX4WSd5QgmFmV4fbjMNlvvSynXj0cKWPUvwndkUHigEmDlAxBI7QhLAbuJf8owd+5cAOEIut+c/QBX"
	@"D8AxLARGEo430Sg2RFZLKmRHHBV+LfWLakB1PKyMfpNvalTgsMhWz9aecN/k+5SOOGaOnzt3bjaQev/5+49jkxwTGSKtRpwK"
	@"wmNR9SihrNKyjjEkXP42HzoNCn6o8y9DaOXJtzpmYkAQfD9Ax84OvW98m+QYA0w/PuCAAwBAmwAWLFgAAFDKqS8dpWJ08tqd"
	@"KCo5WuhoK9GOMR6UatPnAilb46V+Sx/QtVo1dIPKkyGt0Dn5G2HawAh0WaSS2+EYI8KvqOWQ6cggg2wPDNXjRJFWIPdrjqJF"
	@"SlT7j5efSilmAts7hRTBkwKqPUD/rlT2D45JTa4AYJsAJp2U66hSqqybVUvOAccoQAArRqIhgeal05GBPyW0VUPCDCKBzJ4A"
	@"/fsGwl1V9mI6Ko5Z5M+fPx9AKADMmTMHnufpkq7u5XBMAaox6ZCj8pjxrH5hHeoOqIFi5cY4ADoCQKB3exp+d+D8V6YApt83"
	@"NTVh9uzZAEIBYNbMWTA1AdzL4SgH7Rmv66uX2nNGEtJHrKIt64AodEKXaFPQet/8Ji27OEqUOz1PwZSy2wYCBVaCece4Y4az"
	@"1iOng1oyUIHK+9XYGRxsgTC3b1Sin5RCvtoU+f6eH2FtFG1MCkwKJBgMhoBA7+Y+/ZoIyka0OCYlZm6fPXt2NN8LZkZLawv2"
	@"22+/2EEOh8MxWdjvuBnwRXpMJu/hMjqaqPypgxkEDx7aN3cCcL6rUwErAgD19fU6OVYQBEgkEli8ePE4N8/hmPhwtTk4TGUI"
	@"UAEDHrDfsTMRIADlcRY1uSHGm1ERAPKot5j17xISnRt0CGA1fH7H2LBkyRIA2h/AM1LBIYccAuhcAK4vOEaVkfSwwhEBZB1D"
	@"1v5CVxLRwohgRxPYNwvvRSp2nfgx1n3BUFZUgGN8oTAFcP28OjQcUQOf+2ICQKyscwmi22iPjOVcv9ixbCe3iqn1TZYrHb4b"
	@"9Al0bOwO902WJMeOXKLCT0IgCAIceuihOg0WszYBAMBBBx00fi10TFiYp8Cqt5htNFpduQG02jAD35xjZqJ2/0RB+/9UREoB"
	@"f0eA7i29AFwEwFQg31wvzEti1AJBEAw+0+EogFaflrJ+moCQwtCTenby5zx5BRzjzwHnzgNIO73lm/+n2uTHzJDw0LO5F5k2"
	@"kxfBMZkhIgRBACEEFi1aFO2LTACLFy9GfX09+vr6ItWZw5EXuyYqm4mvsv2lYG7zAiaAQnZTEfZlzjmO2K4IVyzRj5ncC0H6"
	@"GbCurZZNDJStleAYewQEOFAQNQKzzmxFCmkd6sbWdMf5k/+UYoO3jxGW8mcsQ0nzmqtgklzlOd78y4wEkmh7fYd+RlJoXwnH"
	@"pIaZ0dzcHCX+E0JkNQBz5szBvHnzALhIAEc5mIGjOvtMOcPa8AfvbBCZi6euEkIXjxmHtaL5yEZkkAELYQXFVQ6T1XJ4/WfU"
	@"WoRCvZ+JkYCHfS+3h0e7yX+yY+b0BQsWxKr/CkB7A9bV1cVUAw5HUXKriw2zz4x2Ep4x8fCmbD4E9+5UCeHXcMAF8+DVAyoI"
	@"9HdkbeUyKsmjWAAsB/mZjOxeXGAL/5EApxLoWN2b3eeY1Nimfs/zoJROiCWMbQAADj/88NjBDkde7AGDBESYU73c1XaxAS0e"
	@"vTT8VVK+ATR7TYQpjPQ+UaQURuEEMEbVTyCIalWETC1IC36UIMy/dDb60Q9PCQhmBMhuTAQG5ZSYjve9QpNvKccUbF6sbzN0"
	@"Jh4OhYHBFyl4r+hYznlDrOQ/1mbwhMTA9gG0r+80pzsmMbY538zxJiWwALIT/mGHHwYA5Oz/UxsSZcxiE3bCq5TpIsyB6KJn"
	@"qwYigBVj+hHTMPPkaejngfL69CRGsUISSXSv60bfHh0W6Xru5MfM6YcddhgBVmig/cthhxwGwFUFnKpQqMpmxSXPi0SlLSDs"
	@"lYui7IpGqOw2tlTQa8sVEagqTKz/QVcshJwGcFB6f64WBI/Oe8HM8JBA26puIABIoOIOvI7qQykFIQQOPfRQADkCgBD6hVmw"
	@"cAGamppcUaApCAk9kzMzTvnCCTj0HQeH+4fOD85QCIhLVukb7WWp9k2d5IdiCX5GDoVt4cJtYBFtDL3Z+2IfjgFG4DQB4wgR"
	@"gYQWYOU0iYPfsQgDGIAMwzODQbUhjB4+f78aC7mOWOlEVHb0CItBjoV5zRBhGW79fmTrXxTqz0wMiAAAY/eze/U+t/6f9Jio"
	@"vtmzZ2PhwoXRPsDSADAz5s2dh/333z92gGPyQ1IPmlQvcMa/Ho/Tv380MDO0jQ81oU3lfhLZbK3NaQPGFTOWzT9zLhqOSSDN"
	@"A7qLVuk8V05vGbnDIUFKD35HgF1rd+ldzLHSQY7Jh5nLFy5ciJkzZ8YW+NF3rpRCTW2NcwScYghJ4IDRfOg0vP3Oi3HwF+ah"
	@"ndusuODi/SD0fR/yuEmFLRTFPnbl8yE4Soc5+/yXvmcBfG8ArIyLnfteoHwkSKL/jQx6tvUBKNF+55jQmLl86dKlAOIm/kgA"
	@"YKV7wnHHHReeM4UG9KkIIUoAMu/cOXjH8ovRdEEC3f098MgDZJQ2pKSLmeQjekFcPMyq3PK7HCbjKZTgpFQK3TMqDZzTNoLK"
	@"u2nVscq6ZYdnE0SsJoFjjBEEpRgthzdj/pUz0cN9ABEYAoq02Sb2/bK2tUtQ2SF3udcprz9b/jCW43+8j+W/X9mQijZmhQSS"
	@"aH+uF6qPQ/u/bTxwTEbMWHz00UcTEI8KsNJHwRwEwDkCTkZMRyBBICaoQGHpBw7CpXeciYEDetCT7oPwJExYkWMo3PKpmhCh"
	@"89/hf70E3gwB5SsIKAwVQjpVvkUiQg1qsHXl9vD3cW6QY0wwc/mxxx4LIK7d94DQDhQ6ex1++OFoaGhAb2+vSwk8SbC/cApV"
	@"/pQknPYPx+PQv12Ebt4LlRaQUui/6Yj2kphI/SOeXnj45zqqDxH6sdTPr8fSaw9AL3dBSomAGKJIH9Wh+NURJVCoj43cr1Sr"
	@"+inhQbUTdj23R99v4ry6jmFCRFBKoampKTIBCMuxOzbOMzPmz5+PAw88MDrZMbGxXdQ8T4IDRsP+dbj8j2dj6dfmo1O16eIg"
	@"QickYVMAp8zvXmCwaVyAIIaZda3wpyjzzBLVs0YdbFOSOjhWMMjKuOYYE6LMfiAwKxz51wejZoFAoBiCBASLMA2OipI+WWdj"
	@"uP3KRuiMahCjOF7m9+q3NliRKrGDdJZBVgIeEmhf24OuN3q1TKBcX53s2Pb/+fPnD4rwE/aBQRCgtrYWRx55ZOxkx8TF5Agj"
	@"TyKT8TH37P3wzgcuxsyrGtCd6YIUHoQU4QypAFYjn8I4So/jcIw+BCjFqJtXi8OvPwjd3AcBGf6pWC9kTH6hTX82pXwkkcRb"
	@"T+yESqnYKtAxeTHf8/HHHw8p5SDTft5ecPzxxwNu/J4UkNCe0UHGx1HXH4Ir7zwH/qFpdPu98GQiFPLCVKFMMNX9RqLaj84n"
	@"rVWaSGYCx8SCmcPVP+Po65cisYiRYR9R0ciio9gkEgAKqboozA0gA1BaYttDWv3v9P9TAzP2nnLKKYMcAIHQByByDgv/Pemk"
	@"kwAgKhjgBvCJiZCkw/kSwDnfPQVHfuFA7MVu+AEjIRMAwnGAAVIyzI0OU9m+bHQPy/4eFCpLOgJbvH18uWVbc+8Vrw3gmIgI"
	@"ocenhgPqcehHF6ObOyFZZ5s09v0i8SjZnwr0q3jfEJG4YHvqZzXpqqDpLHb93HVXaEYyESRMVmSK1UdjQSeDsG9g+3YrKGYI"
	@"z0PXuh7sDu3/yo3pkx5j/08kEjjxxBMBYJDmJ/ab7Qg4a9YsN/FPYGQY4lc3txZX3noeln5hAXYFO6AUIPPmRQ9NAJNhNeSY"
	@"OoQLlOM/cwS8+YDvBxXOGDn+jKTyIIdauDrUYe/KLqT3pXV2T/eaT3qipFjz5+Pggw+O9tkMMgEwM2bOnIlDDjlEH+BsRROL"
	@"ML4/CBTmnrIf3nH/hZj+thrsS++BIJF/gUKw4oXDmPsxbrbDUS4kdChryzHNWPLXc9Dtd0AQQyGIJQWa6IxIAIDW6El42Ha/"
	@"zv7nfLumBmbuPvroo1FfXx9p9GPH2L8YlQGQNQO4zlLdxGqcW/H9h77/IFxyxxlQR/WiPz0AKRPaS9gaFFkRolz3IkwGavKK"
	@"F9OLk2U2gkSp7iJDDWL5cp/nDn6VqsNeyvkxs2pu/v98x8OZy8YKIv28qYZw1rePgz9LZ/1DnmRMwy3XOxidpEdAhWWEdZKq"
	@"7FYs14DlpW8l57FrAMTqTeS0JW+b7LoUdt2K0O+GmQElID0P/i6FbSt36k/BQWkPwjEpOO200wDkz+1TcEQ79dRTAYBcQqCJ"
	@"AUkBVgDXAGd87ySc8etj0DOrHX6G4UlPH1N0bsqGQxFECYIf5fzriMIfHKOOEAJKKRxz/eGYd8UspDJpCCERBqQOOr4SQuNE"
	@"RCkfSfKw9/Eu9G3t16tCN6RPCYJAC3onnHACAfkX816hk43aoK+vzzkCVjHMDM+T8P0ADQsacMlPz8GMy+vR7rcB7OnEP7nO"
	@"b9EOq0OEu4gIAgJC2BP86H33k2lQZmc6GRMEaS3X9EOn46S/PwIdvA9SJoZw+Js6mIHeaAESKoENy17Tzr4STgCYApg5e8aM"
	@"GVFYfz5z/qA9QgioQOGggw5yhYGqHQI8KeD7AfY/ew7eff9lmHF5HdpTeyHJgxCcLTVqNltdaNv9iSDYrJ7I8mYuNPmXl/ym"
	@"HPWr+TdX7VkVwkKuytXsBrTtOVLpOoF5VCAAgsAecMa/HI/Mfv0IlIr2Q1DkRW9vUgFekQ5UisnJ3uKleEtpdpiPn1TBGgKF"
	@"agEQCxDHaxkMvkGuSYFBxJAJiWCzwNYHQ/V/4PrlVEBKnQfj+OOPx9y5c/Pa/4ECJoBABfA8D6eccoo+yDkCVh0m+5kfKBxx"
	@"/aF4+7ILwYem0BG0QyZkWECnVEwsoI7dN5kBHOXhntjoI0LHv6M+fTjmXNWMbr87qgEwWSk7TDV8jxUDdaIWOx9tQ/9bWv3v"
	@"NLlTAzPZF7P/AwUEAHPy6aefDgDkOk11QWHsMxPjjH8+CWf//FjsbdyFgWBA20Ep7hxYGnrFQKSjnLPn5TmfLTNCNazKqwmn"
	@"LRs1KMxrMeesWTjxnw5Ht+qCJOlK/eag32MCBFAb1GPDHW8BQJmLAsdExtj/zzzzzIL2f6CAD4BZ8Z966qnOD6BaCE3xuoSv"
	@"QnJWEuf98GTs/95ZaAt2g0jo+N6IAhn4qIAkGGYANFlNgpiKvzgMnXhFFHEXKC3RSuUpx4RQ/O/Wc8sTDaDHWxnz6nY6gcqh"
	@"V/6Muv3rcO5/noSBxk4gw4CXdV7N19+NOYDz/N0k1sn93gsl3KEwwZD+Jb7fvl8+siV/Cx8b+902L8VcdUT0U+xdtvskAwyF"
	@"pJToW5fC1od3ACZCZSjLnmPCY6L55syZg+OOOw5AYS1+3r1GVbRo0SJXF6BaYAkKJ/+Wo6bjyjvPx8z3NmFfui1PfP/4fFcj"
	@"HVMm7gJFP28BEeWg///bO/P4uKqy8X/PuXcmafbuhZa20FIodGEpWwulhdKCbCLIpoAC4vZSFsVXXndxeRVREUR/4AKvIKAC"
	@"ytYClh1klUXAgtCylu5L0iZN5t5zfn/ce+7cmcwkM8kkmSTny2doMrn7cp7nPKuldAgp0Erg1Doc/tsDSeyhSLV5CNn70iyt"
	@"bvQlueJudOwj0D5UUc07d6+hbXMb0nGs0B8kGGG/9957M2LEiLz+f8ihAJgFfd9HSsncuXMzNmrpfYQQSAHaV0z66ESOWXIY"
	@"yQMVzdtbcJ0EGtVBpL+l5GQWCAgCtwJDm3UBlBghRNCjKqFZ8Ks5jFpYzdbWZoSbWX+iN573yJrQG7c4V6Rg9Anq++dbXqPA"
	@"1dAmWf7nN8MFbOj/YMHI8EMPPRTI7/+HDuoAmI3MPWQu2HoAfYaUArRGaZ+Dvr43h9+yP9t33EKqrRU3IYlH42vtR5985BtT"
	@"4oVKfBTF3G5B0Eo3u51u9n6BHBHaYQGi2EdnfQo6Bq2jT5yMyO08557r2nRM1myLWKpleUwRBwRSSBwh0QnNwl8cxMRPjKIp"
	@"tY2kWxF0+ROioHuaj+w6+xkR+TmyUfJ91/4ZEwjtpGv7U/yxBdto/wk26OQtAhS0/oVKWcH6hzax/oWNgftWaaQWOFr0Y0ub"
	@"pRCM/3/2QbM79P9DBwqAiazdZ999qK+v79CMYOkJBNJ1UErjNiQ56v/mMfOySWxyN6B9jeM60XKlIJdRsbAVB9ZoYgfHMkEE"
	@"dRU8fA7/6Wwmf24sG7yNSNftVUt2lytP9pSZQBsNs6Oqg4ohVPPv/1uBbtMIxxT4IuNfy8DDuO/HjRvHjJkzou/yLp/vD0IG"
	@"gQQ77rijTQfsZYQQOK5EeT5Dp9Zz/D2HscMZ9axvWxfMtmWQr5+O8i/lK22m6oUNs9q0Dx7sDkYdCCy0tr7WbiKkmVlrDv3p"
	@"AUz6rx1Y563DlbLX01O7Xnq6dMcZtzd1tm2tIJFw2fav7axc8kGgSIW5//Y9HfgYGT1nzpyCJu45JbqpIGVWPuywwwCEtQD0"
	@"AgKEkPiez85H78TxSxdQNRu2tG1Bum6Pqe8ShQiLAkk6Nue3O2CC6GiVVUAlTr7WuzryZ6pgoC3imDPNsCL6dIeiWwQrhdYK"
	@"Zc7BFlrpFlKKoKZ/hWDBNbOZesFYNrdtwJVuMO/V6flvT41GcYGfz3TfsWKgQfhBXUhTxCcP8SI/mcegok+73gFR8a723yvh"
	@"UU09r9/8Dm2bUpFA0FqTftMsA5G4fF64cKGAzmNj8pYCjm9w7ty5SCkj34KlZwiinQN//95f3pP9LtuDpsomPM/DdZ2y1t1F"
	@"yYfjcj7bDuinh10OmBRXd6jLEdfOZseT6lnbto6kU2Eva6dotAbpQOuqFK/fsjKY/evgb5bBge/71NTUmNi9Tt32Hdr0Te7/"
	@"9OnTmTBhAlpr6wboIYQTCH+3NsG838xm78t3ZVPFenzfx5GyF1/hYg2FwZIlVwAKj8grmFJ1ErR0n4wiVQKkE9b336WWY/86"
	@"n9En1bKpbQvScVFCZXa46yPK+fnRWuP7HpViCCv/9AFNK7cihUCr9hlCloGJ8f/PnDmTXSbtUpC8zlsJUAgRzfprampYsGBB"
	@"9J2ltEhHon1N/a61nPC3w5l0zkgaU5sQKqjqp7ILmBRQ5a+QaP9ckfaaoAhQ4QNtUJIYrTPkddfkdtqUWcj6PT0gd9iKNUSJ"
	@"+LUFLa2BNR8ZravDmyYdiSQo8jN+wViOW3o4NXOTNLVtxXUTYTCyyLrXxRmzu9oOuKN7n5kJmmcHGfX545ku7c9FkH7mOzzO"
	@"WLR/RmYNEsdxcZqSvH7DiuD7wk7XMkAw8mD+/PlRt8zO6FSam40eeeSRaK1tOmApEena5jst2JFj75vPkPmwuW0zjqwIF+py"
	@"fH6RxPcj0EVK1cGa/Ralo5lWyjZOpiC01NGsXyVg/6/NZNFdB+Ht2kJzazOudCkHEVaQIttFa1Upz075mmonyeq717PupQ2B"
	@"O7EMrp+l9zCyecGCBQUPQh3GAEA6qvDggw9m+PDhbNiwwZYFLgFpf79m+ud3Y//L96CpeguqTeM6SYJAovzrl+T6RwOWDkyF"
	@"gNYqHDjSykBfDMTZgVg9sX1Dd7ZvBL4QoS3EKgA5iV8X4Ui0p/CVYtReIzjkJ/sy9PBqNvvrEJ6Lk5AooSm0015fkHlo8Qeo"
	@"D45Zg3IUNCf55zX/Dg7HAWzI1oAnPf4EWXsTJkxg3333BQrL2ivIAuD7PqNGjWLu3LnWDdBF4pHLMvT3iyGSQ34xi32v2Y3G"
	@"yo3oNo3jBDpZELtjpKDILPShwy1mDZDxSUi+QjoZ7YHbCXozk/XjNdZynky24KOABK1cBXk6IuN8etDMn59YcaJO9q+EMUiX"
	@"r9DqS7TWmIxV5fk4VQ4HXboPJz10BLWHJ9jsb0aKRHpE0iLKLFFduKT5CkDlstbnagMc/xu0f04yn8v02x1/7+LLxFP5NMaE"
	@"n1nvP2Nf+Qr9BEuDUPgyuDa+UlQ4laxaspm1T4azf9+mow4mzHi8YMECampq8H2/oMlIUZL8I0d/BF2sbdgCEKQEIZCuRPma"
	@"mvHVHHPHPHY5fzSNqc3By+2IXjP49yVd8d33jwI99tXIhZAirCui0Uoz4fgd+djfF7H3D3Zlc8MGmv0W3LCLZbRO3x1ueZNL"
	@"c5ZQsb2Kl695PdBC+8ZoZykDjjnmmKJenU5dAJA2JRyx4AgaGhrYvHmzdQMUiAgrKgoZBOr4nsfYuaOZf+0B+LttZ3PrFhJu"
	@"MvLXlcPAF/i18/wtS6vsism7K+Z3ocOAu6L31vMEgW09kAnRj4g/B6brnMnp12GHyTEHjmDml6cy5vg6Um4ra9uacBwHIXO3"
	@"9B2wVzP+0Bc9hBoJH/6mFNVONWvv38zqR9ZE2USWwYOx0u+www5R+l+hVvqCFACzgwkTJjB37lzuvPNOWxegCIQUCK3xlceM"
	@"z+zBgT/Zk6a6zbSlUlQkKsKK8ualTgdZZhYQibf+hMjsqHVkYhTRepmLtmszGln949t0wjr6GkECGfMtmbE9n8InACUDd0AU"
	@"BN9F020uhSAy5Ra/uRyFh4LTz1/oKL6XPAGv8fsi0ob/YM3BN/ga4a+FxsEBR+B7HsoPFIGxB49h+md2ZcwJ9aRqUzSmGnFS"
	@"LtJNZDy32c9XvoSKQhTIjHcg+/mPUNGy2S6BXNspLCAwfdA6fNeC4kXZ728XM1i0CY4UCO3jIKjYVsXzP34m8Pk7DMZHcNCi"
	@"tcZxHJRSLFiwgGHDh4V1YwoS7YUpABBomo7jcMwxx3DnnXdaI1OBCEegPIWoEBzygwPZ8+Kd2cg6tKdwHRcdOgdKTzjgFLpx"
	@"AWD8hiIwWXSB/u8gKvKx1jIcyXvqPpY5IlBwpQhSWX3tg4Lk0AQ7HbEj087YjZFH1JOqaGGb2opKgetWEG/alBb88XgUS5pc"
	@"z6RGaUWdW8s7t3zImifWBoWUbJbWoMO8Px/96EdFsVb5ghUAxwmaz5ggg61bt1o3QCfIsJ5/1U5VLPzVHEYfPYwN/ppgVt3j"
	@"aTpFRibLcC4WJh90NZp9ICkABZUVFmHhJBW2YR3oerEJVJOhhUiFqXwopCMZs89Idjl+PBOOH0P1tCStpNiiN6JTGuE4BG3p"
	@"812jfv/wZJLH1B8FBYoCS27nNIuFhV/Wujx1+QuAQGs14B8/SybGOj9y5MgoSN/I6kIoWAEwVYZ23nlnDjroIB544AHrBsiD"
	@"CGdFylOMOWAUh/1+fxJTPdan1kSmmbjilI7ch1gYNDoWRizixXqESgvqcJHIjBqNobG0q1j0s8hj1hY6qDYotOlvr8PjzGH6"
	@"j5tIpUSa4ibE3BaiPGYimeZcGRtL8x1fbiGUz20rwtn/QJt4CQIFNYjcFyCDZ1D4Cl/Heh5Uwohpw5h4yDgmHTuO4QfW4A/x"
	@"2UoTjV4zmkDZNR3poGsBnaUy++d7/gvZb2f7zLF23u3E393cG859nIGarvG0ot6p49Vr3qTp9a1hTYWOj9Uy8DAFfw4//HBG"
	@"jBgRVI7tCQUAgjrDruty7DHH8sADD1g3QA6C/H6B9hVTPz2F2T+ZxvZhTWxNteE6idzrpCffRaEh7Z8XmalJfR41r2XZKAEl"
	@"JyN2Iu4q0UHQZ3+ZyMaFaqwsryCo1KeUH6Scag2RhQOGjBnCiOn1jJ2zA2Pnj2boPjUkamA7rWxgPcoDRzhImUD1YjJ6/7c+"
	@"dY5Ag/KpcF1al3u8fPXrgSXWBv4NSkx57OOPP75LT39RCoDRLD5y9Ef4n6/9j3UDZCGcIP9WVgrm/OAgdr9oHI1swPdERqR/"
	@"Lrp6BdsF+ZWKaJv5Av/SQYIZ5yUU6Z7lA5XsaxIGYxJme7gCqQVmTM6+EsXeaxH9P59bp5DvyawJHwr2yPse98nH1nPrHRrG"
	@"N1A/rY6hM2sZMW04I3evo2K8xE/4eKTYprfgeyqo7ickjox2UOSZFk++Z7/PFeAewrzvDbqOhy/7J9s3tIazwAF6wpZ2GGXd"
	@"WODHjBnDggULou+KoSgFAMDzPCZNmsS8efO4++67rRsgxHEEvq+pHlvF/P93ICOOrmdDai2ucJESlM4/G1YZ9yyeBWBM9zle"
	@"bhEOsFlpwR3VLg/G484fEIGMCYQ8hh5jeVAKPywd7GizbPDJNJWHyxtXRJ7j7Flyl+rJZzqOR4cH1pYgFSHDACBU8J0TbMRr"
	@"9dEpjR83/3bzqHXOreTbahF7c0DUQHJIBZW1FQwZk6RhbD11O9UwZHyCul3rqBqfZMiYJBVDk7TRRgqfNppp8X1I6SgAUEjR"
	@"6WSgXapgJ5RKsc00++dXkKIlMo4t7EUQ204+C1tJFfE8LYS10lQnalh91xbe+NPbgauxg7HFMvAw7455nxYtWsSIESOKiv43"
	@"FK0AxCIOufvuu60bQIAUgfAfM2ck8687EGeqR2PrBly3ojRm8G5eZd35mNd1BIFpOGp40v8oycAtg7LOYoxg0ikTcKWLUgqt"
	@"FcoLLQNSgEwrEoG5PVSU0rmW6W0KwhVFkJQhdboJlAzTM2WYsBH+LhICx5UgJdLRSCEQjkNySJJElYtb4VAxJEmizkXWSkSD"
	@"IFnvkKx3SdYLcBVBUWhFKwqFT4vayraUyRBxQqHvgKNyGnrKe0AoKOouz899jAYhNe6mCh7/5uPgEbxy5X3BLT2EUgohBKee"
	@"eqqArgVuF6wAGMFv3ABHH300I0aMYP369YPWDRCv57/bmZOZ/fPptAzdRktbCjeR29/fVxSaYBXN3fPcTnOfzfxeawX4geAy"
	@"wQz9jFL0BRBC4vk+lfsJ5t6yDw5BcRuFF5ZuCYPoorTPuGFfoyJVIBC+5q86XEsgUNFMNvg+0CFUGISZ3lKmDUaH3/qARuKE"
	@"3/rR9x5tbAe2+wo80DgmBDAIPg3Lf8uwPG/GJdIdRfX3PPFaAaog/TOfu4Q83xdmqTCm+YKi+ruIrz3q3Xpevuo/bHxxcxj4"
	@"N/jGXUs6+G+XXXZh7tziiv/EKVgByG46MGbMGI4++mhuuOEGHMfB87yid94/CQba6OWrFBzyvVns+qVxNKnN6JRCOqYaR6Gz"
	@"//QUPxBAGh2q9rna62a3701vJW2izNi6Tg9peQ3HYW+AQMyomE8xl60zPeinUmFlMiHQQuQVoNlC1pjX42b2fOdY+HXsmGJn"
	@"+pntVkn7+TOWid8LD4WmsW0DCDfje9PWNn4Q0bZEKKbDey/Q6esZavlm3fQlCp8Zcx0jlSGr4IxO++JN50JiAX+B8uAEWxMS"
	@"HI1EILUTZICgMZadoLCTij1LMW0gz43PcE+F/1Okx5NCJw55I/wzlklno8SfmczlC3kI4svkdhsVHdVfLFmWQ60klYkhbPun"
	@"xwtXvBZWWbTCf7BiFIBjjz2WqqqqoqP/DUW7ACD90p5yyinccMMNQg2iCBQBCNdFeR5VOwzh8F/PZtRx9Wz2NiCFg5RON+ZD"
	@"RiQYyViqoy503zrr92LWtehQUDuORJB+GYO7aoRubsVGa5M9oBFaBdsSAiFdIvGTR8LERYXMmr3qDJWhvfAz9gid9W1aaRh8"
	@"d1eLzDicPkcLNIohrdUs/e8n8Bq9KC3bMjgxAv/kk0/ulsm1SwqAefjmzJnDhAkTeOedd6LvBuZDaawfOszv9xix93AWXT+b"
	@"xAzNltSGQPvSwSxPdNvvL8iu+d07FD/cG8Nz6WML+t9zFGREhJciwzQTm7m3s0Abl0qevO+8KYfZ2wkXabf9UMDnmaznL0uv"
	@"Y2EJ/c+t0x3iQbfl0JLY91PUJofy76vf4f2/r7IV/wY5Zva/1157ccABB0TlgLu0ra4ehOd51NXVccopp0QHNTCFP4TRWiAk"
	@"yldM/ugEjl06D2a00ZTainTCWZrQJQn600KjhcioFV5MBz1hHJLamI1jrYFNK+Dsj3YQ2gmXUwXsJ1xABnNIJ3QzFHqcuVwC"
	@"WUvEPqUh3hY2vs987YlzuSbaH6eKPkIHPuBA7savbXY719gOwu8DT3/wQcq0mT7jBHLfO0H6k+9k8p+jRgsVCD2hg8dXkdWK"
	@"V8U+GWtHG811bdvtSwcVE4XSEH46Wr7dpcp6rrKDnuJPS7522IUgtIg+fYZp/e2Dm6xk2/MpnrnsxcgFO+jMMhaAjEp/p516"
	@"Go7jdCsLr8sKgAk4OPXUU0kmk2IgpwIKSeD/VYpZl8xg/i2zaB65iTYv1WXNq8cpZFTNoGsCNxqEzaDeTygLA0OG9CP96VU6"
	@"iPWw9C06cCtVba3jiS8/R2pjW/C+2Vs1aBFC4HketbW1nHjiiQK6Fvxn6JYCYMwQc+bM6ZYZopyRroNWikRtgsN/M5u9frwr"
	@"692NKJ+oHnqvU8h0q1hhHhYKEEKng8UKIApuy/I3WwohrXQVY+Ep/WHk3mkQQ1i+97Scj637aDzlU+fW868f/YdVD69BJhxr"
	@"+h/kGEv7woULmbjzRJRSfaMAmNS/MA8R+mDuUmriJkVBYGpRns/QPRo45t557HROPRta15FAllj4R97ZnGbn3Mu3/2SYPbUT"
	@"fgq7xUEvgGA9FRxKQZgiJH4XIuz7chaefZ3z/d7R+tnLpK+9jJmRZebEPm6+j037O9XnyPpbtHMd7SfT1ZDOyNC033b6k84w"
	@"yNhnaKrP5RbpqqISXzffpzvbDNwhmgx3XOSCKf/hKf7s+dqnJjmEDcua+OcVL4exRwPXymopDKMAfuITnwgiiLqpBHercovR"
	@"PI477jiGDRuG7/td7iJXTgghkDLosjTx2J047r55VB6saUw1kUwkB4CqU0J0GL4mRc4o844oCzN8N8kvvHrTni/y/FzMuv3/"
	@"oU6nlvZPM7k5bF9pXNfFebeSB7/wJKolnPX3w3OylI547v+iRYui77q1za6sFK8JYGoRf+xjHwPol26AqLoagVlfSIGvFDMW"
	@"78lhf9qflrFbaEu14boV1sydRVR6Rgh0X7lE+pDMGWjGFL39J9/39pkqCem6Erpf6jPRs4SmLjWMRy58lqY3gk5/NuffYoT9"
	@"aaedFuX+d3fCXbLareecfQ6O4/TrYEAtBEI4KF+x39dncsCVe7I5sQ7laaR0inOpx5SK4g5C5v4UtNP8UeIIhZYd+Q/TyztZ"
	@"2eQdHq7SuAhkVgB6Z7N7LQqt3FY6OjI153MFdEbmOevoQ1itT0eplenvc39yH2vGdxnZHDG3EfFHM30i0blE/zfuBgmxCPli"
	@"bBUFRfvnMe/nd0N03SWUvW4g/P2MKxI81zpcXkbukvw/Zz4P3XVTdIQSoND4WgVuOM9nhDOcl3/wJivueBfpOrbanyUK/quq"
	@"quKss87qdvCfodtbcBwHrTUHHHgABx98cL8OBpRCoHyPgy87gFmX7cZGbw1Su0jHBLoNDooSCKQfosFzhQJ6f1juzh6ttaFc"
	@"yHUnBKBSHnWJGt67ZT1Pf+/5oKiYDfqzkBb2ixYtYtdddy2Zu70kczDTlOAzn/kMgOiPcQDSkSjf54CvzmT613dhvb8OV7oI"
	@"1xT3Ke6cBm5RpCzC6nfF+v8NfRr93kWibnC9fczGhdCl4ImezTPsj/cxk+5c2yL3lH2thMDzfNwKl23PKB5a/A+EF7gCrOnf"
	@"Aulgv3PPPbekb1hJFACjnRx//PFMnjwZ3/dLYp7oeULhJcD3fHY9YyL7XLY769TqoNuZED3a3CMiZurPayAu1h0Q33xBZm0z"
	@"Kkl8ZFQiNv/SwcakcNAIlNDdNpX2phDpzr7Mdcx2e2RuM1agp4DMgsztBG6DnIVooo05UXR7hosn7vqJmbaDgj/BJ7OhT74i"
	@"P12nINdAhouk4+1k/5xvm4URFm3KOl9zbYilZPYUUsc/EjxFIukiV1Sy9NOP0bquFaSIzf6Nna0/jKmWUuM4QfrnzJkzOeKI"
	@"I0pqZS/JE2X8EzU1NZxxxhlRemD5o5EOKKUZMWs4c6/cnw3O+jAPvq+PrbfpmiNWxmrb27lKqTDmhXxXNO7fLo+rXrQfv4uO"
	@"/9Kebqj4lKJld5cPQYMjqG0ayiPnPk/ja00INzvob9ANRpYcfPaznyWRSHSr8l82JVMpzYz/rLPOora2Vqioi1kZI0FrgVvt"
	@"cNgvDiA1tAnt6wyhNngwXklFcdGOPXQ4gx3dkQIAfS64sih+Jl5cTELPzMr7Ki4i3KcGjc8wNZLH/+slPnhoFU5Com3QnyXE"
	@"lH7eYYcdOOWUUwSUNtOupAqA7/tMmDCBk046qV8EA0okWikO+Pre1B1UwdZUC0KKyH9fCj++MnnJSqB90B5oT6N8jVIK7SuU"
	@"n0L7Hkr5aCVymmdL5sE1o2hGcZR4dDqA13FZ34wDUUEiYI7F8xcpjLk8ShAJXigd7auYaO94NH5m8aX09YybuJWIFwjKOkdt"
	@"eshnbSeKWo9/YtHqiOgaRttul1aR2acg+uRxT3TXLZLr/mW7SYLjjdfaFxn7zbWd7PuUvd9ivs88T4Hp4Ji5UNfdbYWhQUs8"
	@"7TPSHc0/v/Jv3vjDmziui5/KVee/9G4aS3ljsshMkP1ZZ53VI7V2Sv6Ea605//zzcV23rFMChQw0q5H7D2eP8yez2d+CK0ut"
	@"sAi0Al/5aFdTmaigJllNTbKO2kQDtW49tYkG6pMN1CZrqEpUIhMOWih85fXwxCQ+ymY/UO0rwGUTibp+GujY45bzIjSaMrHi"
	@"9yj9NziwB9ASX6UY7g7nlR+t5LmfvYzjuCU17Vr6P6bOTl1dHZ/73OdET7jWu9QOOB8mWGHvvfdm4cKF3Hvvvd3uVtQjGOuq"
	@"Awd+bSat1VvRniipOqSVRmlNRaKCSqcCv1Gw9eXtbHp5A+tXbKRp7Tb0Nh/hSJJ1LvU71jNszwbq9q6mdnI9KpGihWZUm4/s"
	@"MUtKOPNvZ24WBeseSgU9AMrd29O7DAKJXiD9OzOglKSV7ZTyGZYYypvXfMijlz4dWE97XOG39DeklHiex0knncSECRPwfb/k"
	@"VvWSKgCQnhFefPHF3HvvvUKX4RRRyqCt785Hj2fMR4axyV+P4yRBd11RUSbSHoH2PBKJCmqpY8tLW3nxpv+wcun7bH6rEd3c"
	@"8eVIDk0yasYIdj15Z8adOAJntKZJb0WmNI4TCua4abJYP3CUeqTTvwgdmjwBbczXHRynThsjlabDFMDcGQjpY5Ymej5+iLrn"
	@"hUaxBX/iZEaQB/dCZ2wsS5OM36NYVLshIypfxC9I+ziA6Ov4McSeh2LPJ34dSnXN0xX5cu0rcGfl21exxxA//lyugoKvR/wa"
	@"hte2Oxki8fXTz7dG+YqGxFDevWEDD134j8ANqbUV/pZ2KKWoqKhg8eLFoqfEaMkVAGMFOOywwzjkkEN47LHHysoKIARBoxNX"
	@"MPPC3Wl2tyI8idCq+++gBl95NCQa8N4UPHH5S7xxy0pSjSkAHCTaCdIOg/sZiNlo9qyhbVMb7z+yivcfWUXdlXXM/OLu7HbO"
	@"TrRUb6Otra2E1oCYAtAtOo9MyOefNUehcyzTnyjtq5ktyXLvT7T7Jvwp9oe+ci0Y4d8bily5kT9zU5JSHsPcet6/YT1//+wT"
	@"OJ5EofqtG83Sc5iYuqOOOoqZM2eilOqRmLoeiXIxvoqLLroIoMe0ly4hBUprxh26IyMOrqXVb0WGnQ27g9YaLRXD3OG885sN"
	@"/OWQpbx67RukGlM4rkQ6El8GbgHf12hfBdG+vkZ54SdMCXIdgeNKGt9o5LELnuHeox+DF5PUJhvwlB8da08NrqLIcMPOigAZ"
	@"AZ+rR0vcRNwfi8lE+fUlLRihY58CiMUb5CvD25sMVuEP+a+5p3yGuyN453cbeOC8xxGt4f0qp7HRUjaY5+KLX/yiiP9eanpE"
	@"ATCRi0cffTTTp0/vMe2lS4TXccqZE0klWoPo/C6G16sguB8/rPE+bPtwnrtgOcs+8xgtq7fjJBwQ4PsK5YcR10qHZvYcQ7wO"
	@"rMW+AuVrhBRIV7LqkbX8ZcF9rL5pK7WJelJ+a7ANXaD5P6OvQDp6PDciiADo6IETREfuOvk7B5hBUGZEoOdeBnonEyB7n4V8"
	@"b/6WVmLSEftCa2TUA6DzjIZ828kknfORuXzwgGQXsclYM8cxdFSQpzO6Ywbv7cyOfOdVyDWJExUoKvDkMzIpyFLfNChfMdwd"
	@"znu/Xs+yzz4BbcHr59syv5YcGCv6wQcfzPz581FK9VhhvR5LeFdKkUwmufDCC3tqF0UjRFBgo2aXasYeMZLtugXZzQ52Wgej"
	@"SV1zPY98+jle/MWrwc2S4Kf8oiZy7batdFCXwJW0bmjl3jPv5+1frqauop6U2o5TqAIQJ6oUl31Q8T71QV+ETjYULld44yBD"
	@"f5zplxd21tijlEpz0ZqU9hmaGM7Kq1dz/xcexlEySDW2JX4tnXDBBRdEk+meqqnTYwqAlEFwy6mnnspuu+0mysEKYOr7TDxq"
	@"Byp2EPhejilpkSjlU89Qnlr8Cm/c8jauG2hvuV7wQsw42fUHtNYoTyGlQGrBwxf+g9V/aqI22YCvCoyraDeg5dJK0vMWQdAS"
	@"ueNtGgVAFO0ysApASG+ZPPoQLYKuj6rc73VmsQK6pbkDKI3WPsPdkfzr+ytYdv7jSAQKH2Vn/pY8SCmjsr/HHXdcj8vNHlMA"
	@"TAWjqqoqLr744r73dYnwfy7scvRE2mjttlalfEW9W8+bV7/Pv3//BtKVeF7PBDsqFfh38eDh8/+B96pDRXJIpqKRUdgnTmxA"
	@"04KgjrypJW/cATGzMzIskALZgt0UqBBShRmEGhUbLLOLvmS4HsJjyWeSzbtuN8hV6Cb793wR43kVlVi9/Y622bmCE7svMetL"
	@"pydToLJVSDxAxvexX/KeV163RZ5thofdUz01CrnW+a5Dpv4VF/rpd8G4+TpSYHyZzuSQWgQ+POlTr4fzzEWv8NTX/xnM+tF0"
	@"xWhnGTyIMB7toosuIplM9rjc7NGat8YKcPrpp7PzzjuLnvRldIYQgV+9enw1DfvWsJ1U57PcHMT9/pVugu0vefzj28ELrvye"
	@"fbu10ghH0La2jUcufpbq1gYQushOfIUsm20t6HRpy0BgEFgkehKBIOWncF2H+sbhPPqpF3n55/9GOjK06vX1EVrKGTP7nzJl"
	@"Ch//+Md7RV726NaNFaCmpobzzz8/8mXEP72BABwhAc2oGSOpGJkIzOddPBYNKKGo1EN45nv/IrXJo8PeLSVE+xrpCD64fxXv"
	@"3raeWqcubMdcqltZqOkzmPJoHRQC6rBugKWfUALTdz+iO66o7HFMCIGvfKoTVVSsqOa+E57kP39cEfhw/VzlfS2WTMzs/+KL"
	@"LqaqqqpXmur1+HTcWAHOPvtsxo8f34dWgGCfo/cajhaKQB33C6r5rwRoGdQNlxrwNQnpsO4fTay8+/1eD+rROvC7P3flS8it"
	@"ya7vP8uUHX4Z/JPHmBHNZEKbaMF7zWO+jtfMz4iuz6pX351JqdDta9IXGhE+UIj3Ech17tq4yDqJ54jfl/z7Ks11LYd7JePX"
	@"iKyiTSFaaXw/xVCnHvWPBH9d+BDvP7Q6SP31fSv7LZ1iZv+TJ0/mE5/8RK/JyR7fg6lnXF9fz1f/+6torXtdAdDCBOAJhs6o"
	@"xSeF0MbXVwRRmo9PNTW8eeO76O2612b/Bq0VQgrWP7eeD+9bT6WsDGYZha1Nrlle9jedXxmR46fsRTIzC3IvM4iksKVfo2nf"
	@"I0OroP7HCGcM7/3fRv7ykSU0vtWI6zg97hK0DBzM7P8rX/kKNTU19FY33R6VxGZmbVIZPn32p9lzzz2F53mRZaB3CGbIslpQ"
	@"M6kyDADsOJApY+3YjdCA40paV6d4d8mH4Ze9K7yCKH1AwfLbV5BgSOGFaPII3HZBch1tI2YxCXL7TSZAuwXJpWx0uGNLDzG4"
	@"zPs9gQ7rPRBOKHzPx3VchrUO54VLX+f+Tz2Kt9lDOgKvTCqfWsofM/vfY489OPPMM0VvdtLt8RgA81FKUVlZySWXXNLrGQFC"
	@"gEKRHJagYrRE4+EEVbgLW1/p4KM1SkGCIWx6eSvb3tkWDAZ9oOir0OS/+pl1tK71EW7cDJEVuZ9h5s2N1GlzZ2CGz50FkCZU"
	@"AHJoqemYis5Nypn23Y4tBh0ZCbpjLs5XjCif2yDXMXWovxSb0ZCRPZHn09HJRJ/4smkFoJAMiGIJWhQXrlR3b1+9azQShO9G"
	@"+F5oH1q9FJWJSsR/qlh6/D949n9fxJESLcFm+VmKwcz+L730UioqKkre8rcjes0Wb7ScU045hWnTpgnf93vdFVA/opbK2gpU"
	@"V/tqa4FGkcRl4/NbQNNnWQ3BvgUt77Wy+fUtuDjdUqzig2l3xtXyndB3/azK71w6oEALj6V4JBLP91FSUe82sP6Wbfx1wf28"
	@"d98HOAk3GFWskcVSBKZPzt57783JJ5/c6/Vyek16GS2nsrKSr3/969F3vUmyrgKRNAFzXdm3DtPuHJqWb09/18tE5ncpUa0+"
	@"jSu2kaCi9ywrIn3v2gVElaGg6SzIM+96eXLhy5uOYzysbOqcXBH+aEj5rVQmk1Str+b5z/2bpac9SvO725CuxPd8gqZ+NiPG"
	@"0jG5Ms++9rWvkUwme833b+jV6aupcXzSSSdx8MEHi57ob5wLcz2dIQ7CkSgNvlBdsAQIBBKFoHltC9B3A6rW6WGmdZVHgkTe"
	@"o4mbeTuqDx/VcEfHnowc29TpsAelVVAIKLzIQhP0O1C6IPN1IcV/CjKzx5A6U70LXjZZVP377GXzuRgKMqHHyy8X4grIKNec"
	@"dsUEuRLpzIg8K8c+oVsFHbl4ZJ7z6HbVW6Ggk+yAjKMsYP/5Cvhk3p/SR+BmKowC5Wuk41CfbKDxrjbunf8Er173nyDuRYLy"
	@"wqwibdP9LIVjZv9z587lhBNO6JNqub1uvzYBDpdddhlCiF7pFGj2IJMyiuTv6oYkApSiraW1REfXDcJr17a1peBiQIXNZDUF"
	@"K6G65+eVxc68y3cMjvtZCnn14tdWUc5n1nd01ZqXaztZ3yiNr32q3CFUb6zjn4v/wz0nPMzG1zYhnByV/eztsRSByYj79re/"
	@"LUxQfG9bxXtdATBWgHnz5nHkkUf2aqdA4YApXNu1DQQpPyqaefQt5jx8pfEoLOq4EAVAUHhhJN/zg4GwM0WuG1PNuBm+0OVV"
	@"uZrrRZGCPDLLZK6jzAR/0AsdXZIbnTHr1+CrMMJfjmLTvdu54/C/8/JV/wYV9MnQ/qC/8JYuYgS/7/scddRRQcc/v2965fRR"
	@"BFvAt771LdyEK3pc8zHm6pRCdXOw0DrogDdk6JASHFg3CUf/ZH0SjY8Iz61D4Z7PBUCsnjmigNrtwQI6dAFEu4xFn2cW89HR"
	@"J2MrhSgkuuOo/FxCMDLRm+JCInPZfDXhO3s8iqv138kJFZQZYMz4WZsIpb8WOr9eFSu+1FlfgPa18Ys/JbOdouvzF9l+N2vP"
	@"3dKC4s+9QOAphXY0Q92hsLyCx8/6J3ce+3c2vrgZ6QRal+3kZ+kOJh4ukUjw7W9/WwB9FjfSJwqA0X4OOOAATj3l1B7tdxxH"
	@"tehw6tR1JUD44CKoGR8oAMXV4S8tZtyrGT+kJA9Qhs+78LXInNHmXrP/BNH1Ft29X3Fffz+nD4tBmU6W2tf4+FS71VR+WM8r"
	@"33mb2+fdx2v/9wZCC4QTxAJYM7+lu5iMuDPOOINZs2bhe70TC5fzWHp7h9mtbr/xjW9QXV3d81YAoG1LG6pNEbYF6AIm8t2n"
	@"bmpt8HMfdPgIuvEJlAJZ4TBsUj0p2krTD0Bk/VvIsQAg20n3zmadlm7QLpG/bw+ne2jaK5K9gUApH89voyKZoLq5lnd+tY6/"
	@"HbqMp779AtvXtAZFzAQIX/fvS2wpC8zsf+jQoXz7W98O5F4XmtKVil5XAIyQN1aAKVOmsHjx4igWoEeaBIXjStO6raQaU8gC"
	@"BGW8DaiOAgc1wpG0kWLMrGHIStmNlMJuIgCtqZ9aQ/0eNUEMgAhN76r42yoII8RNIHN4jYSQHd4TIQWSsCxhB8V8OiqkE306"
	@"qDPfbeWhwCI88WMs5Ji7RSEtgGNktuJNWwDSz2eBu81yeeRKdewoWyTXR8X0v+KvT+9ZM7TUCKFAgVI+STdJfesw1t3czP1H"
	@"PMWjX3iaxv80Ip2wgJnvg9I2hdJSEszs/6KLLmKn8Tv1mvU77/H02Z5JX4yvfOUrTJw4sceKA5kXt3ldC21rVNeK5oSBfy4O"
	@"rbqV+ml1jNh7GIigIE9vY5SYnebugFsL2qck42cYW1b48pFiYIdISzmR41nUhKZ+SYVbyVA1lKa/ejx47HM8cPoTrH56HY4j"
	@"w9beOiPV1j7Zlu5i5N2ECRM4//zzhfL7VvhDHykAZkZpUh8aGhr4/ve/n5EGUVpLgEYIiWpWbHt3Ow4OupP6ve32rUELjRIa"
	@"7YNfuZ1dPrYTsRT43kOA8hWiUrDbqbvQynacQsvMdrZhU8okGvEyh77s+yKEKIvCJ3ldDH3oXy5XBoM7Ju1qDMwjyldoqal2"
	@"qqjXDWxesp37jn+au05YxnsPvY8UAkdKfF/ZID9Lj2DM/9/97ndpaGhA9UUN+Sz6Vv0g7Qo49dRTWbBggfA8D9d1o793VwkI"
	@"fNTCWLTZ8mJjUDRHCmS20IwVohEqXTxFEx8sNVJAs97KpBPHUbFjEqWKyJsvAZJAcZqwaBxDD6ihRbWiJQhjwy/CrAwEJ+hL"
	@"tJIo7QA6UpAKSe8LrrAT1oOPbzd3IaBC5LGOItd1XkGVr0BQpoDL7V/ubP9x83i0LWMqjx1b0RTbF8Acd4fLhwdXQoneHSWh"
	@"JxSMzopBZVdXE0KitMD3UiipqErUU9c8gvW3t3D/R57irqOX8e7SDxBSBMXB0Pi2iL+lhzBFf+bPn88nP/nJXiuC1xl9rgDE"
	@"YwJ+8pOfUFlZ2SMBgWaoXvX8GkCCEF0aoATBjN/zFcmdJTM/M5VeDeQQYcpIEva6eDea5daw6l7+VQoKscoQlsWlpQykEjWD"
	@"YXY8oNGglEIpnwpXUpusJ7GyipW/+IA7FzzIPSc+yHv3fYAUAunI0C1gK/hZehatNclkkst/fLnoa7N/nLI4EqMdzZw5k89+"
	@"9rOYdsElJZzRrv7XOlLrFa6UQdBbFxQNjUYKSZPaxrTFkxi+91CUrxFOz0sN6QR+pOmf341hc+to9psD05LMP3vpVKgJEGEA"
	@"nxYqKDobm/lnZ25kWwVM/fP+KjRttkI/JzTx+8pHSEGtW8swZzje0wleuPBN/nboQzx2wbOse2o9Usqga5/SgVugD7J4LIML"
	@"U/zu3HPOZd9Z+2Jm/z0S8F4kZaEAQDpA4hvf+Abjx4+PAgK7+4IagaVDYd/8dgtbnm7BpQIvyweTLwo9o1WuacQjAOWTGtbC"
	@"vKsOxK1xCALxe+iGChCuQHmK0XNGMes709nqB10AERqhRd5rFa8Dnw8tNGFHV4LSPh1fd5P8F0+OKvRO5SpC034HZmsi+jXb"
	@"4q4iK47ONBHncDfkimbPRd6QAS3Q8RD52LF1RsY2O2l5nGPt8B/TGyAr0yKqLBj4u0V4zgNNg9EiuBJO2I8Dgih+L+WhhI/r"
	@"Jqh1Gki8V817v9vA349+jjsO/zsvXfkaze83B6Z+GbQl91U3qoFaLEVg5NrYHcfyne98R/R11H82ZXMkJkBi+PDh/O///m/p"
	@"NXMdCmcfVt73PpVU092weUc4tKS2Uz8nyfyrZ6OdsCpbDygBwpFoT1M7qZYFv5lNS/22oKphSXYVF/fpIMyC1uhFt2mfxvGV"
	@"VTBhZ8dg0gT7Ix04rELzPlohpSDpVlJfUUvN+jo2/a2ZZz7zKnfMfoC/n/MEK5a8g7fNw3XC/h/KVvCz9D5R4N9l32XEyBF9"
	@"Uu+/I9zOF+k9HMfB8zxOO+00/vCHP4glS5Zo4x4oBWYAeOf+99lvw0yc4Q50K/BH4TguW9q2MP6sEczddiCPnv8UKJCmclh3"
	@"EaEW6SnqJtWw8M+HwO6t+G2tyITstu9Sm2Y+pr1vuL2KimSHx2TyBZWftga0Xy52cP1+Rhq/0OV6LjHLRFkoKsUTV/yNK0pr"
	@"jZYa13GoYAiVVOBvFmx6bhvLl67g7aXvs/G1xuj0pSMRWqO0xh9IASqWfoWRXYcddhif+tSnyibwL05ZKQCQ1piuuOIKHnvs"
	@"MdHc3KzNd93FBOs1vt7EBw98yA6n1rPVbwqCgSAssBIeR4bsyq0kaBzQIB2XjW2bmfyFcVQ2zOWRC5+idV0b0nVABzOPoJlr"
	@"501zImEqdDjrD/ybYw/bgcN+dSB6SgvbW1uQCReNzoy8Lzb6P75frcEPFJckQ9j23vbwHHOeeCQDvfUpEtplO9uRWmbJ+TxC"
	@"0xyzUBlFaOLXPLu2fHqLsXtEVLUoWqfbci/v9ey60C+d7qOjehSZqOA7kQ7h7HUy6kgXu3+FJhDaQom0C8oJGvJUUo1LBa2r"
	@"U2x8fhsf3P82by97j82vN4IXbEFKGXh9Qt++xdKXGDN/dXU1P//5z4VxBZQbZacAGCvA1KlT+cY3vsF///d/U0orgAgHyX/f"
	@"8CYTTpyNFltC6dP1UVogcBzJZm8TY08fxonTF/HkpS/y9j3vBecknTCfUKTNkNljpAi2ExQVCqwHylNUjKpg30umMe38SWyr"
	@"aCSVasVxXTSq3cy763NUQcrTuEmH6qZqHvvSC7zx55WB5SHPYGry/ze82MREMQaFjyy/x8nSW8TSZAvCvAY67M8pFI4DruPi"
	@"UoEggd4s2P5WGyueXs2qJzaw9ul1NK3cGrmdHAQ4AmU8Bioem2Kn/Za+QwiB7/tccsklTJ8+nez09nJBlGsUrOd5pFIpZs+e"
	@"zYsvvqhLqUFJKVAunHD34VQd4bC9bTvScRCkzTNxAZrPApCdm60l4Hsk3WqqvGrevXUVL1+1nA+fXZfhKxfhbC3aSSy40FA5"
	@"vIJJp0xg+vlTqN49QRNNKKVxkeEMSYHILPurYpkA+QL+4v4nrTVoTcpLkawYgvt2NQ+e8yQfPrgmDMAkb8EkY5Wpn1rHCY/O"
	@"Z+uwzQglEXkDXHJE/eUoF5xNdmnadhaAnMSPIY/1Jp+GVCKLSu8SWgD6yDURPFOBFA6CbUOLWqy9buBpCrNFZJAx4+KQJIlL"
	@"BSDQTT7b3kyx8bktvPePD1n30kYaX9+Gty2V3pcjwq6XOirRmz4Gov2W56hmGQwYWbXvvvvy+OOPi0QigZSyrHz/hrJVAIy/"
	@"5JFHHmHBggVorbVSJUjbEeA4Et9TjP/IWBbefgCbxSakdEK5YQat3IIg302MB3doBVpqakUNYpvL+sc3s/LOVbz39Cq2vdNM"
	@"2+ZUZLqMqICaUVWM3H04Y48Yww7HDad2tyqa2UYqlcJ1nAwJGfnui53rZwyU4CtFtVtF6zOaB856ko3LN+G4wfXpDPOgz/3x"
	@"/uxyyWg2t2wmkUyExpRCjivz+OPteAtpzZvP7JzhviH3MpnE768JoItXQyx3irP9lCo0Q0tAh4WgtAgeKB0Y9HVYIEqhkQ44"
	@"uEjApQIHF5oU21Ztp+k/29n0UhMbXtrM+tc2sOXdraimrCwcRwYzetVeUbZYyglT4VYIwcMPPyzmzJlDOfr+DWWrAACkUikS"
	@"iQRf/vKXueKKK0oWECjCaj5aaD5yyzyGnzSE5rZWHDeHnxqKVgDCL4LKYhKqZAUuSdqaNNtX+Wz/sA21VpFqDTqhJ6td3B0l"
	@"VTtVULmDgyd9trMd5aWCCnsye78mJsLM/Io5dxPsp1HAcDmc9+/cwN/PfZzWda1INwg4LGhbMvCnJIclOf7uw0gcCC2t20gk"
	@"EjlmYLmEVLYCoNFCoIk8Jl1ChCsKQBUi7XLeX0GHlTrjpxD/Ll+GYK7XrKNlOlV+sn6JjqcHZhk6bVKPxgtB2FgHEAIHGX2C"
	@"dD0XBxfdJklt8GletZ1NK7bQ+Po2Nr7ayNbXm9n49iZSm7I1YQIrUmDuCa1UpT8li6UnMDJq8eLFXHnllcJLebiJ8jP9G8pa"
	@"ATARwC0tLey///689tprpVEChEAKUEozbO+hfHTZPBprNwcNdqKBtHMFIN+1iwctCiXwlY9G4TgJcBycaD4U5m4T9CL38PD8"
	@"QPI5QiKEHw288Va/waa7bgHQKggwHMFoXr1qJQ9f8gS0hq6RIlOlhAy2Vz+1lqP/PJ+KPQVNfmOom4gorSDuSkifS9bxK4WW"
	@"YenmghSA3BJTaBG1KfZjs/vsNLC0uyKddpahAOS7FDniNzK+FzmWyTzEjreT628dbqs4C0A8Cz5j6ZgXwQh2U0o7EOwSJ/pP"
	@"hv52ifY13hZFaqPP9jVttLy7nU1vbWb9W5vZ9nYzTe83s31NG15TimyCGZOIjkl3UtXSYilXjEV00qRJPP/c86K2rrYsiv10"
	@"RFkrAEDULvHhhx/m8MMPRwhRGlcA6VS9A76zN9O+OZEtbZtxHBcyqtrpmDKgMwf72Kwrb8xAhiKhI6VGCBHMeAkG2yAuIPh0"
	@"1qgok3zSJnYI4faEEGhPU5kcQn3zMB790j95+devIR0HtCpa+EdHECoB1eOrmHv5Qez08RG0iG34KER4bGaAD2aHIAius7ly"
	@"Cj+UPyL6Nzr+8BtFWiFKn72Z7aevc9qIn96vj0LFlAEZ24PZY7CV+H7zEReg8WZI6QJKIjzLzO+zj72jeAmznfbNlnJZV8In"
	@"CRktLwJTe0wrCZZKB49KZHQf0tkDQV9f4QlIgdfqs725ldamFH6jj7fRp219ipY1rWx/r42mD7bRuKaRljXbadnUSqoxBa15"
	@"zkqme3LoMD1Pa53/CS5GIbJY+hjHcfCVz5J7logjjzoysmCXM2WvAEA6HuCCCy7gF7/4hXZdF89rbzosFuOrdmscTnjgSJIH"
	@"KNq8NoQMJ65RLlp3FIA8fuoOtMLi7kk6ACvf7M8oAL7nU1NRR/L9Ifz9vCd5e8kHuK6DVipoJ9CNZ8EoAQDjj9qRsQvGIGvC"
	@"45Eiw5QrCa0AIh2uZ5SPqDeEUYYEhDZolNLo7EDQqPlL/IqIUJcSqPCclNIxy4lZLr2NeBfK9AIZwQSxXYr0DpXOENDmPI17"
	@"xGwnfW1F5nYyv4p2Fv1Ni5hwzjy0SL1IafxU0MUuirtTGke4wb31VGBRUQpfaWT4TCrlk9oOfqtPqs2jtbENtVWjmhV+q0Y1"
	@"+6S2ttHStJ3tTa2oFgVt2ceaiRACKQJBr9HpCP0Onq+8ct4qAJZ+grFMf+5zn+NXv/qVSKVSuK5b1rN/6CcKgJk1Nzc3c9BB"
	@"B/HKK6+UTglwBNrXjJkzio/edxibhqwP90lRCkDmRjufwXcUS1AchSgAGi+Voqayjq2PwYOffYwt/24MLCBKh7PGEgRYiWBm"
	@"rfrBM2XpGkb5CaxWBIqZ1Ok4yuwI/HyPQiHC3SoAljIm3sjO932mTJnC008/Lerq6oKxUOSz8JUP/UIBgLQr4KmnnmLevHn4"
	@"vq993y+RKyDId9/3gmkc8PNprE2txXVkGEQGWsVnhSotvGPf500VLMBEXxBdSE8TWqCVwMOjLtHAu/+3nkfOfxK/0S9dpcJc"
	@"+5UiqhMABHqTyLwKIuu6ZKsvGbEWsf8VIivi66ssE3OxsXud703nWTfXnnqeQqIB0s6F+O+5rR2QpRj2j+HCYulxjH/fcRy0"
	@"1tx///1i/vz5ZR31n02/UQCAqJjC9773Pb7xjW/oRCKB53ndVgKECBuF+Ip5PzmQ3b80jvXeehLSDfzIuhQKQP4ZekEUrQAE"
	@"JnnpSGq8Wl7535U8/e0XgmIpodWjnMm2kBR7j+PZDoWtQNeFW9/IeovF0ocIIXBdl1QqxVe/+lV++MMflmW5347oVwqA1joq"
	@"BnTEEUfw0EMPlcwVYPzAGsXhv5zN5M+NY2NqPcJ1MmvJ9AcFQEt8X1GVTJLcUs1j5/+TN/6wIoi27idpVaVSAApdt9jlc63b"
	@"n94li8XSPYzf/8ADD+SRRx4RjuOUbcGffPQrBQDSroAVK1aw3377sXnzZp2rR32XCKPxdVJz5G/mMe6TI9mQWkdSumiTlybi"
	@"BX9iU7+M2IC4yTQ7fqC01zvjYVNB9oLvK2oTNbT9R/DgOU+z+rE1QV8BpchrI+5fj4HFYrH0GabgT1VVFU8++aSYNm0a5dbq"
	@"txD619GSDrjYZZdduOqqq0p70UMhKFoF9537CCt/t5phiVH4WoMvEfkqyRWt8PWMtNUafO0zNNHApiXb+euiB1j92BqkI9C+"
	@"skLeYrFYSoCRQ1dccQXTpk3D9/1+J/yhH1oADCYe4Mwzz+QPf/hD6VwBEFgCdDB5n/O9/Zl26c5sYhNeyiPpynSUuw7NPSLs"
	@"NW6s/Z1aALrpDogfqgl28xXScagTDbx6xQr+8fV/ordrpCtQXgGKS/98DCwWi6VXMbLmYx/7GLfddlu/8/vH6bcKgIkHaGxs"
	@"5OCDD46qBMYbBnUrrz2sEaC1Zs8zp3DQFfvQNmIb29q2IWWu8ryx4kQ91FAml29JoPE9jyGJaio31/HYxc/x79+/Gcj2WG6+"
	@"xWKxWLqHqfY3YcIEnnn6GTFixIgo66k/0m8VAEgXCHr22Wc59NBDaWtr00CkBJQkr10EN3z0XiOZ+/P9qD+0mkY2o9t8pOvG"
	@"ZtG9qwAIRHCe2qfWbWD7a5q/n/Mka55ah3QclPLtrN5isVhKhPH7a61ZsmSJWLhwYb+o9tcR/c9pEUNKSSqVYr/99uOKK64o"
	@"ff6lDoMOHcGaF9dx20eW8uLX/kPNpmHUJOtQUqF62Lduck3jwl/5Ck95JJwEQ90RfPCHTdy+8P5A+Luyx4/JYrFYBhsm6v/r"
	@"X/86A0H4Qz+3AJhj930f13U544wzuPHGG0sbDxAipAjakaIZtudQZv33dHY6eRS6IsVWtqLagmWkEJmyt5BGQp1aDIIK+cpX"
	@"aKFJuhVUUsWW57by4mXLeevOd6JjzIhFsFgsFkvRZJv0HcfB8zyOOuoo7rrrLqGU6helfjtjQCgA5t/GxkYOPPBAXn/9dW18"
	@"NSVFgBAOWgXdCEcdOJKZn5vChOPHoBo029lGm+ehVbomOlKFDV3S5ePjxxz8kkcBCOunazQJN0kFCVwq2PT0Nv79m7d4/Y9v"
	@"4TcHWRBCa1R2GVaLxWKxFE1csJuI/4kTJ/LEE0+IHXbYAaVUvw38i9OvFYA4vvJxpMOTTz7JvHnzUEqVrGtgJgLhACrdtW/Y"
	@"tKHsdtLOjD9uDJV7upAM2vu20opSftCe1vSoD9urxsvkahV2atMgZDDLR4IrXSqoIEECf7Nkw7JGXrn5dd65dxWqxQdEWM9f"
	@"hUqEyTCwWCwWS3cxhX2klCxbtkwccsghUQbaQGDAKACQDgq8+uqrOf/883vEFRBHSFMQKLiGTo3DiL2GMn7+WHacN5y6qdUk"
	@"RrlIx8GoBB4+KmxO6xMIcQ24OLgkkTi4uOBJWla30vjSNlY9uJ637nuHxleb0vt2ZNg7PV6JfuDcS4vFYulrjAy58sorWbx4"
	@"sRhIwh8GmAKgtY7iAc4+52x+/7vf97gSAOnmN0FznfB6SqgdV8PQqQ0Mnd5Aw+Q6anZwqRxWSaLGRSY1wpEoBX6zR2tjipZN"
	@"rTSvamXLfxrZ8noz61/dSPP7zdF+pJAgddA6d+DcNovFYik7TNDf6aefzk033TTghD8MIAUgHg+gtaa1tZW5c+fy/PPPa9d1"
	@"KVXnwHwIZLpMcFgYKNfuhCtxK1xkQiDcILBQtShSrV77XvcQxBGIYHavlfXxWywWS09jhP+0adN48sknRXV1dbtsrIHAgFEA"
	@"4hhXwBtvvMGcOXPYsGGDFkKUPiiwI0Q6kCTdO6DjngWmK2HQ+TY079vJvsVisfQaZryur6/nkUceETNmzOhXLX6LoV/XAciH"
	@"0d6mTJnC9ddfHwVx9Kr2pkOBrzTKD+oFRMJf5P5oHSyrfRVZEKzwt1gslt4hXuznt7/9LTNmzMBLeQNS+MMAVQAgnbd59NFH"
	@"88Mf/lB4XhndRJ3nY7FYLJY+w0weL7vsMj72sY+J1tZWHLdM5EYPMCBdAHGM6eaTn/wkN910UxQU2J3+7xaLxWIZWBjZcNpp"
	@"p/HHP/5RpFIpHMfpl13+CmXAKwAmKLC5uZkFCxbw9NNPa6PlRb75AX4NLBaLxZIfI/z3339/li1bJqqqqgAGtPCHQaAAQFjP"
	@"X0ree+89Zs+ezfvvvx9VChRCWAXAYrFYBiFCiMhdPG7cOB5//HExYcKESGYMdAb+GZIu5bjTTjtx6623UlVVFTT7DYX/QEzv"
	@"sFgsFkvnaK2prq7m1ltvFRMmTMD3/UEh/GGQKACQDgqcPXs2v/3Nb6NazlbwWywWy+DDRPz7vs/vfvc7Zs+eTVkFi/cCg0YB"
	@"gLSf59TTTuWyyy6LMgNMnIBVBiwWi2VwYGLBfvSjH3HyySeLVCo14Cr9dcagiAHIxmQGfOELX+BXv/pVRrlgGxhosVgsAxsz"
	@"5n/+85/nmmuuGZBlfgthUCoAWusoAPDjH/84t99+e7v0wMF4XSwWi2WgY8b6E044gT//+c9Caz1o3cGDUgEAIgWgubmZRYsW"
	@"8cQTT7SzBAzWa2OxWCwDETPGH3zwwSxdulQMGTIEGPjpfvkYtAoApNMDP/zwQ+bPn8/rr78e1QgA6w6wWCyWgYIZ2/fcc0+W"
	@"LVsmRo8eHUX8D8bZPwyyIMBsTAToDjvswF133cXYsWPFQG36YLFYLIMVI/zHjx/PX//6VzF69Gg8zxu0M3/D4D570g/Grrvu"
	@"yu23387QoUMjJcBkB1gsFoulf2ImesOHD+f2228XkydPHnTpfvkY9AoApJWA/fffnzvuuIPq6moxWCpBWSwWy0DFVHytrq7m"
	@"tttuE/vuuy8m4t8UgBus5n+wCkCEKRR06KGHcvPNN+M4TlQt0GKxWCz9C9PWt6KigltvvVUceuihDNZ0v3xYBSCGiRA99thj"
	@"uf7666NMAasEWCwWS//BjNlCCG666SaOPvpoK/xzYBWALIwS8IlPfIJrr702cgVYJcBisVjKHzNpU0px/fXXc+KJJw7aQj+d"
	@"YRWAHBgl4DOf+QxXX321GOypIhaLxdIfiAv/6667jjPOOGNQlvgtFKsA5MF1Xdra2vjiF7/IlVdeaZUAi8ViKWNMcx+lFNdc"
	@"cw3nnnuuSKVSJBKJvj60ssUqAB2QSCRIpVIsXryYn/3sZ8L3fRsTYLFYLGWGGZd93+enP/0pn//85+3MvwCsAtAJruvipTwu"
	@"vPBCLr/8cmEDAy0Wi6V8iJv9f/zjH3PRRRdZ4V8g9gp1gBHyjuvQ1tbGl7/8ZYQU4stf+rI2hYKUUtGytmiQxWKx9B5x4f+z"
	@"n/2MCy+80Ar/IhjUvQCKQWuN53kkEgl+9atf8YUvfEGbQkHZ19BeU4vFYulZTJ6/1pprrrkmw+xvLbSFYRWAAjHXySgBN9xw"
	@"A2effbYGIg00e1mLxWKxlB4j/AGuu+46zjnnnIyZv1UACsMqAF3A5JTeeuutnHnmmdrzPKsEWCwWSw8Rd7GaSH/Xdbnhhhs4"
	@"/fTTRVtbG4lEwgr+IrEKQBcxDYPuueceTj31VLZu3aoTiQS+79smQhaLxVIC4gJdax0J/5qaGv74xz+KY489Fpvq13WsAtAN"
	@"jCXgoYce4sQTT2TTpk06kUjgeZ5VACwWi6WbxBUA069l6NCh3HHHHba2fwmwaYDdwFQMnD9/Pvfffz/jx4+3EagWi8VSYozw"
	@"32mnnbjvvvus8C8R1gJQAsyD+MYbb3DsscfyxhtvaKMcWCwWi6XrmIJsu+22G3feeaeYMmWKFf4lwloASoDruvi+z5QpU3jg"
	@"gQfYa6+9bPMJi8Vi6Sau65JKpdhv1n48uOxBK/xLjFUASoQxUY0fP57777+fI444wioBFovF0kUcNxhTFy1axH333yd2HLuj"
	@"Ff4lxioAJcQoASNGjOCuu+7irLPOEp7n4TiOTU+xWCyWAhBC4DgOvudz7rnncvfdd4uhQ4fi+74V/iXGKgAlxnEclB/kqF5/"
	@"/fVc8pVLhO/7QJC/arFYLJbcmAI/vu/z3e9+l+uuu05IKaO0a0tpsUGAJSR+Lc1DnEgkuPrqq7ngggu0UirQbMOugrnWs1gs"
	@"lsGIGRuTySTXXnttZEGVUtrJUw9hFYASkqsngOd5JJNJ7rzzTs4++2w2bNgQ1QroaF2LxWIZqGRPgEzW1OjRo7nxxhvFggUL"
	@"aGtry6jrb92opccqACUk37U0/QNefvllzjzzTF566SWdTCYzCgbZ+2CxWAYLcaEupcTzPPbaay/++Mc/iqlTp5JqS+Em3Jzr"
	@"WEqHVQB6CePD2rBhA2eeeSb33nuvTiQSKKVsDwGLxTIoiAvxuPA/4YQT+M1vfiOGDRtGrmJqVvj3DNax0ksY/9bw4cO58847"
	@"ufjii0UqlYrqW9v+ARaLZaBjxjkz5nmexyWXXMJtt92WU/gLIazw70GsBaCXUUpFD/VvfvMbFi9erFtaWiIFwWKxWAYyZqyr"
	@"rKzkqquu4txzzxXGCpot7K3w71msAtAHaK0xGQFPPPEEZ5xxBitXrrTlgy0Wy4DGCP+JEydy/fXXi0MPPRTf95FSZrT8BSv8"
	@"ewPrAugDTKELz/OYM2cOjz76KAsXLoxSXuyDb7FYBhJRcR/fZ8GCBTzyyCNRQ594oTRjHbVjYO9gFYA+xPQQGDduHPfccw+X"
	@"XHKJUEqhtbZFLywWy4DAcZyoLsqFF17IvffeK8aPH28r+5UB1gVQBpjCQFJKbv7jzZy/+Hw2bNiQ4RKwhYMsFkt/w4xhdXV1"
	@"XHXVVeLMM8+Msp5scZ++xyoAZYJSKqocuHz5cj772c/y6KOPaqM9Z1cZtFgslnLFTGh832fvvffm97//vZg5cyZeykM6trJf"
	@"uWDvQpkghMBNBNry7rvvzv3338+FF14ofN9HKWVNZRaLpV8QN/mfe+65PPLII2LmzJmkUikc1zZGKyesBaAMUUpFGvJf/vIX"
	@"zj//fFavXh1VD4wXDrJYLJZyIB7cXF9fz89//nPxqU99CiAK9osva+l7rAJQpsRTBd966y0+//nP88ADD2gTIWuVAIvFUi7E"
	@"i5nNmTOH//f//p/Yc889M1L8LOWHdQGUKfG0mUmTJrFkyRK+853vCMdxrEvAYrGUDWZMArjkkktYtmyZ2HPPPdul+FnKD2sB"
	@"6AfEqwc+9NBDfOELX2D58uXalhC2WCx9RTzQb/z48fzyl78UxxxzDJDpxrSUL/YO9QPMi+T7PvPnz+fJJ5/knHPOiWoGWGuA"
	@"xWLpTVzXjQL9TjvtNJ566ilxzDHHRB1OrfDvH1gLQD/DdBWEIEDwv/7rv1izZo02Zjh7Py0WS08Rn/WPHDmSH/3oR+LTn/40"
	@"kDk2WfoHVgHoh8QDBN9++20uvPBC/va3v2nANhWyWCwlwfjujYyIjy3HHXccP/3pT8WkSZNsoF8/xtpp+iHxAMGJEyfy17/+"
	@"lWuvvVaMGjVKGC3cvowWi6WrxMcPKWU03owaNYrf/va34m9/+5uYNGkSqVTKCv9+jLUA9HOUUlFWwDvvvMOll17KzTffbK0B"
	@"FoulyxiB7rouqVQKgJNOOonLL79cTJw4MRD8QiIdmbG8pX9hFYB+jrl/8cYaN998M1++5Mus+mCVNsE4tm6AxWIpFGNF9DyP"
	@"8ePH84Pv/0B84pOfAKCtrQ3XdTOEvlUA+idWAejnxO9fPCvggw8+4Jvf/Ca/+93vImuADRK0WCwdEQ/yAzjvvPO47LLLxKhR"
	@"o6JJRLx1r6V/YxWAfk67+yfAS3kkEgkA7r77bv7nf/6Hf/3rX9YtYLFY8hIfG2bOnMkPf/hDcdRRRwFBKV9jYTRjjlUA+j9W"
	@"ARgA5LqHJlPAdV1aWlr4yU9+wo9//GO9detW4m4B22bYYhncxMeDIUOG8KUvfYlLL71UVFVV2Qj/AY5VAAYY8fsphMjIzX3t"
	@"1df45re+yW233ZbTLWCVAYtlYJItwLXW7cz9ixYt4gc/+IHYZ599AJvXPxiwaYADHNOa0/M89thzD/7yl79w6623iqlTpwrf"
	@"99Fa25fcYhlkxFv2Tp48mRtvvFEsXbpU7LPPPqRSqajOiGVgYy0AgwgTxCOlpLGxkSuvvJLLL79cNzU1ZcwGrCXAYhlYmHc6"
	@"LvirqqpYvHgxl1xyiRg2bFhkCTAuAWv2H/hYBWAQkkqlojSe1157jR/+8IfceOONkVvAuA4M9hmxWPo3UkqklHiehxCCU045"
	@"hUsvvVTMmDEDIOrcF8cqAAMfqwAMQkwHQd/3o2yBZcuW8YMf/IAHH3xQAyQSCYyLwD4jFkv/xFQN9TwPgEMPPZRvfetbYv78"
	@"+UAwGchXOdQqAAMfqwAMMrLvt/IVSqtIEfjTn/7E97//fV5++eVIETAdviwWS/8gO8Bv991356tf/ao488wzEUK0y+mPr2cZ"
	@"PFgFYBCS657Hewg0Nzfz29/+lp/97GesXLnSFhKyWPoJ2YJ/7NixXHjhheK8886jrq4uo5GYxWIVgEFIvnuenTa4YcMGfv3r"
	@"X3P1VVfr1WtWA1YRsFjKkWzBP3ToUM4991wuuOACMXbsWMCm9VnaYxWAQU523QDzXXyWsGrVKq688kp+/etf68bGRiBoEhJX"
	@"BOxzZLH0PtmCv6amhk9/+tMsXrxYTJ48GYC2VBuu40bR/RaLwSoAlryYQEFTAnTFihX8/Oc/5/rrr9dNTU1AoAiYYEGLxdI7"
	@"ZAf3VVVVccYZZ3DxxReLKVOmAEGAn3QkUsh261osYBUASwFkWwTefPNNrr76av7whz/ojRs3AlYRsFh6g+wZf0NDA2eccQaf"
	@"+9znxB577AEQle/taBsWC1gFwFIEZtAxisDKlSv55S9/ye9///tIETCFRmz7YYuldJh6/OYdrK2t5ZOf/CQXXHCB2G233QCi"
	@"Il7W1G8pFKsAWArG1A9XSkWNhgDee+89rrvuOq6//nr93nvvAVYRsFhKQbyAD8CYMWM466yzOO+888Quu+wCWMFv6TpWAbAU"
	@"jFEA4r/HXQPr1q3j5ptv5tprr+XVV1/V0H7mYrFYOidbgd555505++yzxac+9SnGjRsHBNX7jIJgsXQFqwBYuo1SKqOqYGtr"
	@"K3/605+4+uqreeaZZ6IHzKYQWiz5yfbvA+y3336cd9554uSTT6aurg6wgt9SOqwCYCkZ2RaBtrY27rnnHn79619z//33ZygC"
	@"gFUGLIOeuOk+LvgPP/xwPv/5z4vjjjsuUqxNvX4bxGcpFVYBsJQckz4ohUQ6weD25JNP8rvf/Y477rgjI2AQrCJgGXzkEvzD"
	@"hg3jox/9KGeffbaYM2cOECrVvkI60gp+S8mxCoCl5MSfKROgZIT9u++8y8233MxNN93Ev/71r2jB7MJC2duxWAYC2UF9ADOm"
	@"z+D0T5wuTjnlFCZOnAgQBdraGb+lJ7EKgKXHiAcNmhoBJnNg+/btLF26lBtvvJElS5bo5uZmID1AGitCNkIIqxhYypLsANn4"
	@"9yaozzzTyWSSRYsWcc4554iFCxcyZMgQwPr3Lb2LVQAsPUZ21oD5LrsZyevLX+fPf/kzt9xyS5Q9ALldBFYBsJQr2c96Lt/+"
	@"rrvuysknnyxOOeUUpk+fHn1v2vJawW/pTawCYOkTjCIQtwq0tbXx8MMPc+utt3LXXXfpdevWRcsnEonILGqfWUs5Yvz6QogM"
	@"E39DQwOLFi3i9NNPF4cddhg1NTVAWjEw68SVXIulN7AKgKVPMXnO8cJCEDQguueee7j55pt54okndFtbGxAMlo7j4Pt+uyJD"
	@"8WZGFktvYUz2RkGFwMQ/Z84cTjnlFLHoyEVMnDAxWFgHZn4h08qCxdJXWAXA0qfE3QTxwidxF8Grr77KkiVLuPPOO3n66acj"
	@"ZcAsp7W2wYOWXkMIkZGzH3/eZs2axfHHHy8++tGPMm3atOj7VCoFgOM6CETGtiyWvsIqAJY+JVecgPk+O4MA4MUXX+Suu+7i"
	@"9ttv58UXX8x4eF3XzXAtWCylIp95H2D69Okce+yx4thjj2XWrFmRJSseyd/Rdi2WvsIqAJayJT6zz06J8lIezz73LEuWLGHJ"
	@"kiW89NJL2syywNYYsHSffEV6EokEe+21F0cddZQ48sgjmTVrVlSsxyxrrARWwFvKGasAWMqWXEFRRqDH/adaa1566SWWLl3K"
	@"kiVLePrpp3Vra2u0jlEczLr2mbfkIm7az05DraysZNasWRx11FHiqKOOYq+99sp4Lj3Pa2etsljKHasAWPot2e2JDa8vf51l"
	@"Dy5j6dKlPPXUUxnZBJB2FdhuhYOLXHn6cUUyu+7E6NGjOeCAA1i4cKE47LDDmDp1asbfTc6+nekH2CyG/odVACz9HiPMsy0D"
	@"AGvWrOGpp57igQce4KmnnuK1117TLS0tGet35C7IF59g6X/EZ/hAuwA+KSW777478+bNE0ceeST77bcfY8aMif5ufPpW6FsG"
	@"ClYBsAw4lFIoXyFkpklWKcUbb7zBM888w5IlS3jmmWf0ihUrMtaNCwjzbmS/I/ad6R/k8sNnz/LHjRvHrFmzmDdvnjj44IOZ"
	@"OnUqVVVVGctnK5ZW8FsGClYBsAw4sp/pXKmFAFu3buWVV17h8ccf57HHHuP555/XH3zwQbvtxesTxHO9LX1PXBh3JuwhMOtP"
	@"nz6dQw45RBx88MHss88+NDQ0ZCyT8lJBI6ssa5I1cVsGGlYBsAwa4n7/XAFbGzdu5JVXXuHFF1/kmWee4YUXXtBvvfUW8YBC"
	@"yEwJs2mHfYMR9vE6ENkC33Ecxo8fz4wZMzjooIPEAQccwNSpUxk9enTGckoptNIIaSP3LYMLqwBYBi2dKQSpVIo333yTV199"
	@"lWeffZZnn32W5cuX6w8//DDn9uJpinGlwL5jXSduxu9M4Ro1ahRTpkxhn733EfvO2pcZM2awyy67UFdXl7GcseLEFTmLZTBi"
	@"FQCLhcxAQkOulK4N6zfwxn/e4JVXXuGFF15g+fLlrFy5Un/wwQfE6xDEMYpBXCGw6Yhpsn315lrlMuEbRo8ezc4778yee+4p"
	@"9tlnH2ZMn8HkXSdnBO0ZjB/fCnyLJROrAFgseYgLaq113t7sjY2NvP322yxfvpzly5fzyiuv8NZbb+mVK1eyadOmDvcRjyjP"
	@"VhDMz/nI1342++9dfcc7Wr+zfWcvl0vAF6IINTQ0sMMOO7Dzzjuzxx57iGnTprHHHnswYcIERo0a1W75uOJgo/Utlo6xCoDF"
	@"UgTZboN8M0qlFKtXr+bdd99lxYoVvP3227z55pu8+eabrFq1Sq9du5ampqaC9pktxHK1WM6VqVBqBSBfwF2ufRVj4RgyZAgj"
	@"R440gl5MnjyZKVOmsMsuuzB+/HhGjx5NMpnMuW40u5cCKezs3mIpBqsAWCzdJHs225mpedu2bWzYsIG1a9fy/vvv8/777/Pu"
	@"u+/y4Ycf8uGHH7JmzRq9ZcsWmpub2bp1a7sgxEKJWxU6WqYQujJOuK7LkCFDqKmpoa6ujjFjxjBm9Bix49gdmThxImPHjmXs"
	@"2LGMGTOGhoaGdtH4ceJ+e1tm12IpDVYBsFh6gHgPA5M2aAINOxNcbW1tNDU1sWXzFjZt3sTGjRtZt24da9euZe3atWzcuJEt"
	@"W7bQ2NjIli1b2LJli962bRvNzc20tLSQSqXwfT+j0E1cOYmT7X7I/huk290mEgkqKiqoqqqipqaG+vp6amtrRUNDA7W1tdTX"
	@"10cz+ZEjRzJ82HDqG+qpr6+noaEhI78+3zWL+/2tsLdYepb/D1VwqnHYsqGLAAAAAElFTkSuQmCC";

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
