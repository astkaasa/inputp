#import <Foundation/Foundation.h>

NSURL *FluxUpdateDownloadURL(void);
BOOL FluxUpdateInProgress(void);
void FluxCheckForUpdate(void);
BOOL FluxVerifyUpdate(NSData *archive, NSData *publicKey);
