//
// Copyright 2018 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

#import "TSQuotedMessage.h"
#import "OWSPaymentMessage.h"
#import "TSIncomingMessage.h"
#import "TSInteraction.h"
#import "TSOutgoingMessage.h"
#import <SignalServiceKit/SignalServiceKit-Swift.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: -

@interface TSQuotedMessage ()
@property (nonatomic, readonly) uint64_t timestamp;
@property (nonatomic, nullable) OWSAttachmentInfo *quotedAttachment;
@property (nonatomic) BOOL isPrivateReplyWithUnknownGroup;
@end

@implementation TSQuotedMessage

- (BOOL)isPrivateReply
{
    return self.privateReplyGroupId != nil || self.isPrivateReplyWithUnknownGroup;
}

// Public
- (instancetype)initWithTimestamp:(uint64_t)timestamp
                    authorAddress:(SignalServiceAddress *)authorAddress
                             body:(nullable NSString *)body
                       bodyRanges:(nullable MessageBodyRanges *)bodyRanges
                       bodySource:(TSQuotedMessageContentSource)bodySource
     receivedQuotedAttachmentInfo:(nullable OWSAttachmentInfo *)attachmentInfo
                      isGiftBadge:(BOOL)isGiftBadge
          isTargetMessageViewOnce:(BOOL)isTargetMessageViewOnce
                           isPoll:(BOOL)isPoll
              privateReplyGroupId:(nullable NSData *)privateReplyGroupId
{
    OWSAssertDebug(authorAddress.isValid);

    self = [super init];
    if (!self) {
        return nil;
    }

    _timestamp = timestamp;
    _authorAddress = authorAddress;
    _body = body;
    _bodyRanges = bodyRanges;
    _bodySource = bodySource;
    _quotedAttachment = attachmentInfo;
    _isGiftBadge = isGiftBadge;
    _isTargetMessageViewOnce = isTargetMessageViewOnce;
    _isPoll = isPoll;
    _privateReplyGroupId = [privateReplyGroupId copy];

    return self;
}

// Public
- (instancetype)initWithTimestamp:(nullable NSNumber *)timestamp
                    authorAddress:(SignalServiceAddress *)authorAddress
                             body:(nullable NSString *)body
                       bodyRanges:(nullable MessageBodyRanges *)bodyRanges
       quotedAttachmentForSending:(nullable OWSAttachmentInfo *)attachmentInfo
                      isGiftBadge:(BOOL)isGiftBadge
          isTargetMessageViewOnce:(BOOL)isTargetMessageViewOnce
                           isPoll:(BOOL)isPoll
              privateReplyGroupId:(nullable NSData *)privateReplyGroupId
{
    OWSAssertDebug(authorAddress.isValid);

    self = [super init];
    if (!self) {
        return nil;
    }

    _timestamp = [timestamp unsignedLongLongValue];
    _authorAddress = authorAddress;
    _body = body;
    _bodyRanges = bodyRanges;
    _bodySource = TSQuotedMessageContentSourceLocal;
    _quotedAttachment = attachmentInfo;
    _isGiftBadge = isGiftBadge;
    _isTargetMessageViewOnce = isTargetMessageViewOnce;
    _isPoll = isPoll;
    _privateReplyGroupId = [privateReplyGroupId copy];

    return self;
}

+ (BOOL)supportsSecureCoding
{
    return YES;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
    SignalServiceAddress *authorAddress = self.authorAddress;
    if (authorAddress != nil) {
        [coder encodeObject:authorAddress forKey:@"authorAddress"];
    }
    NSString *body = self.body;
    if (body != nil) {
        [coder encodeObject:body forKey:@"body"];
    }
    MessageBodyRanges *bodyRanges = self.bodyRanges;
    if (bodyRanges != nil) {
        [coder encodeObject:bodyRanges forKey:@"bodyRanges"];
    }
    [coder encodeObject:[self valueForKey:@"bodySource"] forKey:@"bodySource"];
    [coder encodeObject:[self valueForKey:@"isGiftBadge"] forKey:@"isGiftBadge"];
    [coder encodeObject:[self valueForKey:@"isPoll"] forKey:@"isPoll"];
    [coder encodeObject:[self valueForKey:@"isTargetMessageViewOnce"] forKey:@"isTargetMessageViewOnce"];
    if (self.privateReplyGroupId != nil) {
        [coder encodeObject:self.privateReplyGroupId forKey:@"privateReplyGroupId"];
    }
    if (self.isPrivateReplyWithUnknownGroup) {
        [coder encodeBool:YES forKey:@"isPrivateReplyWithUnknownGroup"];
    }
    OWSAttachmentInfo *quotedAttachment = self.quotedAttachment;
    if (quotedAttachment != nil) {
        [coder encodeObject:quotedAttachment forKey:@"quotedAttachment"];
    }
    [coder encodeObject:[self valueForKey:@"timestamp"] forKey:@"timestamp"];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder
{
    self = [super init];
    if (!self) {
        return self;
    }
    self->_authorAddress = [coder decodeObjectOfClass:[SignalServiceAddress class] forKey:@"authorAddress"];
    self->_body = [coder decodeObjectOfClass:[NSString class] forKey:@"body"];
    self->_bodyRanges = [coder decodeObjectOfClass:[MessageBodyRanges class] forKey:@"bodyRanges"];
    self->_bodySource = [(NSNumber *)[coder decodeObjectOfClass:[NSNumber class]
                                                         forKey:@"bodySource"] unsignedIntegerValue];
    self->_isGiftBadge = [(NSNumber *)[coder decodeObjectOfClass:[NSNumber class] forKey:@"isGiftBadge"] boolValue];
    self->_isPoll = [(NSNumber *)[coder decodeObjectOfClass:[NSNumber class] forKey:@"isPoll"] boolValue];
    self->_isTargetMessageViewOnce = [(NSNumber *)[coder decodeObjectOfClass:[NSNumber class]
                                                                      forKey:@"isTargetMessageViewOnce"] boolValue];
    self->_privateReplyGroupId = [coder decodeObjectOfClass:[NSData class] forKey:@"privateReplyGroupId"];
    if ([coder containsValueForKey:@"isPrivateReplyWithUnknownGroup"]) {
        self->_isPrivateReplyWithUnknownGroup = [coder decodeBoolForKey:@"isPrivateReplyWithUnknownGroup"];
    }
    self->_quotedAttachment = [coder decodeObjectOfClass:[OWSAttachmentInfo class] forKey:@"quotedAttachment"];
    self->_timestamp = [(NSNumber *)[coder decodeObjectOfClass:[NSNumber class]
                                                        forKey:@"timestamp"] unsignedLongLongValue];

    if (_authorAddress == nil) {
        NSString *phoneNumber = [coder decodeObjectOfClass:[NSString class] forKey:@"authorId"];
        _authorAddress = [SignalServiceAddress legacyAddressWithServiceIdString:nil phoneNumber:phoneNumber];
        OWSAssertDebug(_authorAddress.isValid);
    }

    if (_quotedAttachment == nil) {
        NSSet *expectedClasses = [NSSet setWithArray:@[ [NSArray class], [OWSAttachmentInfo class] ]];
        NSArray *_Nullable attachmentInfos = [coder decodeObjectOfClasses:expectedClasses forKey:@"quotedAttachments"];

        if ([attachmentInfos.firstObject isKindOfClass:[OWSAttachmentInfo class]]) {
            // In practice, we only used the first item of this array
            OWSAssertDebug(attachmentInfos.count <= 1);
            _quotedAttachment = attachmentInfos.firstObject;
        }
    }

    return self;
}

- (NSUInteger)hash
{
    NSUInteger result = 0;
    result ^= self.authorAddress.hash;
    result ^= self.body.hash;
    result ^= self.bodyRanges.hash;
    result ^= self.bodySource;
    result ^= self.isGiftBadge;
    result ^= self.isPoll;
    result ^= self.isTargetMessageViewOnce;
    result ^= self.privateReplyGroupId.hash;
    result ^= self.isPrivateReply;
    result ^= self.quotedAttachment.hash;
    result ^= self.timestamp;
    return result;
}

- (BOOL)isEqual:(id)other
{
    if (![other isMemberOfClass:self.class]) {
        return NO;
    }
    TSQuotedMessage *typedOther = (TSQuotedMessage *)other;
    if (![NSObject isObject:self.authorAddress equalToObject:typedOther.authorAddress]) {
        return NO;
    }
    if (![NSObject isObject:self.body equalToObject:typedOther.body]) {
        return NO;
    }
    if (![NSObject isObject:self.bodyRanges equalToObject:typedOther.bodyRanges]) {
        return NO;
    }
    if (self.bodySource != typedOther.bodySource) {
        return NO;
    }
    if (self.isGiftBadge != typedOther.isGiftBadge) {
        return NO;
    }
    if (self.isPoll != typedOther.isPoll) {
        return NO;
    }
    if (self.isTargetMessageViewOnce != typedOther.isTargetMessageViewOnce) {
        return NO;
    }
    if (![NSObject isObject:self.privateReplyGroupId equalToObject:typedOther.privateReplyGroupId]) {
        return NO;
    }
    if (self.isPrivateReply != typedOther.isPrivateReply) {
        return NO;
    }
    if (![NSObject isObject:self.quotedAttachment equalToObject:typedOther.quotedAttachment]) {
        return NO;
    }
    if (self.timestamp != typedOther.timestamp) {
        return NO;
    }
    return YES;
}

- (id)copyWithZone:(nullable NSZone *)zone
{
    TSQuotedMessage *result = [[[self class] allocWithZone:zone] init];
    result->_authorAddress = self.authorAddress;
    result->_body = self.body;
    result->_bodyRanges = self.bodyRanges;
    result->_bodySource = self.bodySource;
    result->_isGiftBadge = self.isGiftBadge;
    result->_isPoll = self.isPoll;
    result->_isTargetMessageViewOnce = self.isTargetMessageViewOnce;
    result->_privateReplyGroupId = self.privateReplyGroupId;
    result->_isPrivateReplyWithUnknownGroup = self.isPrivateReplyWithUnknownGroup;
    result->_quotedAttachment = self.quotedAttachment;
    result->_timestamp = self.timestamp;
    return result;
}

+ (instancetype)quotedMessageFromBackupWithTargetMessageTimestamp:(nullable NSNumber *)timestamp
                                                    authorAddress:(SignalServiceAddress *)authorAddress
                                                             body:(nullable NSString *)body
                                                       bodyRanges:(nullable MessageBodyRanges *)bodyRanges
                                                       bodySource:(TSQuotedMessageContentSource)bodySource
                                             quotedAttachmentInfo:(nullable OWSAttachmentInfo *)attachmentInfo
                                                      isGiftBadge:(BOOL)isGiftBadge
                                          isTargetMessageViewOnce:(BOOL)isTargetMessageViewOnce
                                                           isPoll:(BOOL)isPoll
                                              privateReplyGroupId:(nullable NSData *)privateReplyGroupId
                                   isPrivateReplyWithUnknownGroup:(BOOL)isPrivateReplyWithUnknownGroup
{
    OWSAssertDebug(authorAddress.isValid);
    OWSAssertDebug(!isPrivateReplyWithUnknownGroup || privateReplyGroupId == nil);

    uint64_t rawTimestamp;
    rawTimestamp = [timestamp unsignedLongLongValue];

    TSQuotedMessage *quote = [[TSQuotedMessage alloc] initWithTimestamp:rawTimestamp
                                                          authorAddress:authorAddress
                                                                   body:body
                                                             bodyRanges:bodyRanges
                                                             bodySource:bodySource
                                           receivedQuotedAttachmentInfo:attachmentInfo
                                                            isGiftBadge:isGiftBadge
                                                isTargetMessageViewOnce:isTargetMessageViewOnce
                                                                 isPoll:isPoll
                                                    privateReplyGroupId:privateReplyGroupId];
    quote.isPrivateReplyWithUnknownGroup = isPrivateReplyWithUnknownGroup;
    return quote;
}

- (nullable NSNumber *)getTimestampValue
{
    return [self timestampValue];
}

- (nullable NSNumber *)timestampValue
{
    if (_timestamp == 0) {
        return nil;
    }
    return [[NSNumber alloc] initWithUnsignedLongLong:_timestamp];
}

#pragma mark - Attachment (not necessarily with a thumbnail)

- (nullable OWSAttachmentInfo *)attachmentInfo
{
    return _quotedAttachment;
}

@end

NS_ASSUME_NONNULL_END
