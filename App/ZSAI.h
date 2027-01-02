#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Build 99 AI section root: chats grouped per project + settings entry.
UIViewController *ZSAIRootController(void);

/// Chat for a project (latest chat for that project, or a new one).
/// Pass nil projectPath/projectName for a general chat with no project.
UIViewController *ZSAIChatController(NSString *_Nullable projectPath,
                                     NSString *_Nullable projectName);

NS_ASSUME_NONNULL_END
