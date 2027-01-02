#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Build 99 AI section root: chats grouped per project + settings entry.
UIViewController *ZSAIRootController(void);

/// Chat for a project (latest chat for that project, or a new one).
/// Pass nil projectPath/projectName for a general chat with no project.
UIViewController *ZSAIChatController(NSString *_Nullable projectPath,
                                     NSString *_Nullable projectName);

/// Completion for ZSAISendPrompt: exactly one of text / errorText is
/// non-nil. Always called on the main queue.
typedef void (^ZSAICompletion)(NSString *_Nullable text,
                               NSString *_Nullable errorText);

/// Sends one prompt with the provider, model, base URL and API key the
/// user configured in AI Settings (key read from Keychain; never exposed
/// to the caller). For reuse outside the AI section (e.g. smart search in
/// IPA Tools). No chat history is kept and no file is touched.
/// If no key is saved, completion receives a clear localized error.
void ZSAISendPrompt(NSString *prompt,
                    NSString *_Nullable systemPrompt,
                    ZSAICompletion completion);

/// Same as ZSAISendPrompt with one JPEG image attached as context
/// (screenshot/photo), using the same provider image plumbing as chat.
void ZSAISendPromptWithImage(NSString *prompt,
                             NSString *_Nullable systemPrompt,
                             NSData *_Nullable imageJPEG,
                             ZSAICompletion completion);

/// YES when an API key is saved for the currently selected provider.
BOOL ZSAIHasAPIKey(void);

/// Display name of the currently selected provider (e.g. @"Gemini").
NSString *ZSAICurrentProviderName(void);

NS_ASSUME_NONNULL_END
