//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

#import "UIButton+DeprecationWorkaround.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@implementation UIButton (DeprecationWorkaround)

- (UIEdgeInsets)ows_contentEdgeInsets
{
    return self.contentEdgeInsets;
}

- (void)ows_setContentEdgeInsets:(UIEdgeInsets)contentEdgeInsets
{
    self.contentEdgeInsets = contentEdgeInsets;
}

- (UIEdgeInsets)ows_imageEdgeInsets
{
    return self.imageEdgeInsets;
}

- (void)ows_setImageEdgeInsets:(UIEdgeInsets)imageEdgeInsets
{
    self.imageEdgeInsets = imageEdgeInsets;
}

@end

#pragma clang diagnostic pop
