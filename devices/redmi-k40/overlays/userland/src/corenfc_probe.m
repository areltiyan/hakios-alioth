/*
 * corenfc_probe.m -- an application's view of Core NFC, from a shell (tests of corenfc_server, on by default; corenfc=0 off):
 * the public API only, as an App Store app uses it. NFCTagReaderSession for ISO 14443 and FeliCa; on a card:
 * connect, then an ISO 7816 SELECT of the PPSE (bank cards) or a FeliCa Request System Code / Read Without
 * Encryption of block 0 of service 0x090F (Japan IC). Prints what the session and the card did -- lengths and
 * status words, not a card's data. Its embedded Info.plist (corenfc_probe-Info.plist) carries the identifiers.
 *
 *   corenfc_probe [SECONDS]     (default 30)
 *   corenfc_probe ndef [SECONDS]      (12-06, corenfc_ndef=1) NFCNDEFReaderSession, invalidateAfterFirstRead: the
 *                                     messages' records -- TNF, type / id / payload lengths, never their bytes; the
 *                                     session then ends with 204 (first NDEF tag read), as on an iPhone
 *   corenfc_probe ndeftags [SECONDS]  the same with readerSession:didDetectTags: -- connect, queryNDEFStatus, readNDEF
 */
#import <CoreNFC/CoreNFC.h>
#import <Foundation/Foundation.h>

#include <stdio.h>
#include <stdlib.h>

static int done;               /* didInvalidateWithError: came */
static int finished;           /* the probe ended the session itself (after PASS / FAIL) */
static NSDate *finished_at;

@interface Probe : NSObject <NFCTagReaderSessionDelegate>
@end

@implementation Probe

- (void)tagReaderSessionDidBecomeActive:(NFCTagReaderSession *)session
{
	printf("probe: session active\n");
	fflush(stdout);
}

- (void)tagReaderSession:(NFCTagReaderSession *)session didInvalidateWithError:(NSError *)error
{
	printf("probe: session invalidated: %s (%ld)\n", error.localizedDescription.UTF8String, (long)error.code);
	fflush(stdout);
	done = 1;
}

- (void)finish:(NFCTagReaderSession *)session ok:(BOOL)ok
{
	printf("probe: %s\n", ok ? "PASS -- the card answered through Core NFC" : "FAIL");
	fflush(stdout);
	finished = 1;
	[session invalidateSession];      /* (then Core NFC must call didInvalidateWithError: with 200, user canceled) */
}

- (void)tagReaderSession:(NFCTagReaderSession *)session didDetectTags:(NSArray<__kindof id<NFCTag>> *)tags
{
	id<NFCTag> tag = tags.firstObject;

	printf("probe: %lu tag(s); the first is type %lu\n", (unsigned long)tags.count, (unsigned long)tag.type);
	fflush(stdout);
	[session connectToTag:tag completionHandler:^(NSError *error) {
		if (error != nil) {
			printf("probe: connect: %s\n", error.localizedDescription.UTF8String);
			[self finish:session ok:NO];
			return;
		}
		printf("probe: connected\n");
		if (tag.type == NFCTagTypeISO7816Compatible) {
			id<NFCISO7816Tag> t = [tag asNFCISO7816Tag];
			NSData *ppse = [@"2PAY.SYS.DDF01" dataUsingEncoding:NSASCIIStringEncoding];
			NFCISO7816APDU *apdu = [[NFCISO7816APDU alloc] initWithInstructionClass:0x00 instructionCode:0xa4
			    p1Parameter:0x04 p2Parameter:0x00 data:ppse expectedResponseLength:256];

			printf("probe: ISO 7816: identifier %lu bytes, initial AID %lu bytes, historical bytes %lu\n",
			    (unsigned long)t.identifier.length, (unsigned long)t.initialSelectedAID.length,
			    (unsigned long)t.historicalBytes.length);
			[t sendCommandAPDU:apdu completionHandler:^(NSData *response, uint8_t sw1, uint8_t sw2, NSError *e) {
				printf("probe: SELECT PPSE: %lu bytes, SW %02X%02X%s\n", (unsigned long)response.length, sw1, sw2,
				    e ? " (an error)" : "");
				[self finish:session ok:e == nil];
			}];
		} else if (tag.type == NFCTagTypeFeliCa) {
			id<NFCFeliCaTag> t = [tag asNFCFeliCaTag];
			uint16_t service = 0x090f;      /* little-endian on the air */
			uint8_t block[2] = { 0x80, 0x00 };
			NSData *code = [NSData dataWithBytes:&service length:2];

			printf("probe: FeliCa: IDm %lu bytes, system code %lu bytes\n", (unsigned long)t.currentIDm.length,
			    (unsigned long)t.currentSystemCode.length);
			[t readWithoutEncryptionWithServiceCodeList:@[ code ] blockList:@[ [NSData dataWithBytes:block length:2] ]
			    completionHandler:^(NSInteger f1, NSInteger f2, NSArray<NSData *> *blocks, NSError *e) {
				printf("probe: Read Without Encryption: flags %ld %ld, %lu block(s)%s\n", (long)f1, (long)f2,
				    (unsigned long)blocks.count, e ? " (an error)" : "");
				[self finish:session ok:e == nil && f1 == 0];
			}];
		} else if (tag.type == NFCTagTypeMiFare) {
			id<NFCMiFareTag> t = [tag asNFCMiFareTag];
			uint8_t version[1] = { 0x60 };

			[t sendMiFareCommand:[NSData dataWithBytes:version length:1] completionHandler:^(NSData *r, NSError *e) {
				printf("probe: MiFare GetVersion: %lu bytes%s\n", (unsigned long)r.length, e ? " (an error)" : "");
				[self finish:session ok:e == nil];
			}];
		} else {
			[self finish:session ok:NO];
		}
	}];
}

@end

/* (12-06) NDEF reader sessions: lengths only */
static void
print_message(NFCNDEFMessage *m)
{
	printf("probe: a message, %lu record(s), %u bytes\n", (unsigned long)m.records.count, (unsigned)m.length);
	for (NFCNDEFPayload *p in m.records) {
		printf("probe:   record: TNF %u, type %lu bytes, id %lu bytes, payload %lu bytes\n", (unsigned)p.typeNameFormat,
		    (unsigned long)p.type.length, (unsigned long)p.identifier.length, (unsigned long)p.payload.length);
	}
	fflush(stdout);
}

@interface NdefProbe : NSObject <NFCNDEFReaderSessionDelegate>
@property (nonatomic) BOOL tags;
@end

@implementation NdefProbe

/* (Core NFC picks the session's kind by whether the delegate has readerSession:didDetectTags: -- "ndef" says it has not) */
- (BOOL)respondsToSelector:(SEL)selector
{
	if (selector == @selector(readerSession:didDetectTags:) && !self.tags) {
		return NO;
	}
	return [super respondsToSelector:selector];
}

- (void)readerSessionDidBecomeActive:(NFCNDEFReaderSession *)session
{
	printf("probe: NDEF session active\n");
	fflush(stdout);
}

- (void)readerSession:(NFCNDEFReaderSession *)session didInvalidateWithError:(NSError *)error
{
	printf("probe: NDEF session invalidated: %s (%ld)%s\n", error.localizedDescription.UTF8String, (long)error.code,
	    error.code == NFCReaderSessionInvalidationErrorFirstNDEFTagRead ? " -- PASS (first NDEF tag read)" : "");
	fflush(stdout);
	done = 1;
}

- (void)readerSession:(NFCNDEFReaderSession *)session didDetectNDEFs:(NSArray<NFCNDEFMessage *> *)messages
{
	printf("probe: %lu NDEF message(s)\n", (unsigned long)messages.count);
	for (NFCNDEFMessage *m in messages) {
		print_message(m);
	}
}

- (void)readerSession:(NFCNDEFReaderSession *)session didDetectTags:(NSArray<__kindof id<NFCNDEFTag>> *)tags
{
	id<NFCNDEFTag> tag = tags.firstObject;

	printf("probe: %lu NDEF tag(s)\n", (unsigned long)tags.count);
	fflush(stdout);
	[session connectToTag:tag completionHandler:^(NSError *error) {
		if (error != nil) {
			printf("probe: connect: %s\n", error.localizedDescription.UTF8String);
			finished = 1;
			[session invalidateSession];
			return;
		}
		[tag queryNDEFStatusWithCompletionHandler:^(NFCNDEFStatus status, NSUInteger capacity, NSError *e) {
			printf("probe: NDEF status %lu (1 not supported, 2 read/write, 3 read only), capacity %lu%s\n",
			    (unsigned long)status, (unsigned long)capacity, e ? " (an error)" : "");
			fflush(stdout);
			[tag readNDEFWithCompletionHandler:^(NFCNDEFMessage *m, NSError *e2) {
				if (m != nil) {
					print_message(m);
				}
				printf("probe: readNDEF: %s\n", m ? "PASS" : e2 ? e2.localizedDescription.UTF8String : "nothing");
				fflush(stdout);
				finished = 1;
				[session invalidateSession];
			}];
		}];
	}];
}

@end

int
main(int argc, char **argv)
{
	@autoreleasepool {
		BOOL ndef = argc > 1 && (strcmp(argv[1], "ndef") == 0 || strcmp(argv[1], "ndeftags") == 0);
		int seconds = argc > (ndef ? 2 : 1) ? atoi(argv[ndef ? 2 : 1]) : 30;
		Probe *probe = [Probe new];
		NdefProbe *ndef_probe = [NdefProbe new];
		NFCReaderSession *session;

		if (ndef) {
			printf("probe: NFCNDEFReaderSession.readingAvailable = %d\n", NFCNDEFReaderSession.readingAvailable);
			fflush(stdout);
			ndef_probe.tags = strcmp(argv[1], "ndeftags") == 0;
			session = [[NFCNDEFReaderSession alloc] initWithDelegate:ndef_probe queue:dispatch_get_main_queue()
			    invalidateAfterFirstRead:!ndef_probe.tags];
		} else {
			printf("probe: NFCTagReaderSession.readingAvailable = %d\n", NFCTagReaderSession.readingAvailable);
			fflush(stdout);
			session = [[NFCTagReaderSession alloc]
			    initWithPollingOption:NFCPollingISO14443 | NFCPollingISO18092 delegate:probe
			    queue:dispatch_get_main_queue()];
		}
		session.alertMessage = @"Hold a card to the back of the phone";
		[session beginSession];
		NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];

		while (!done && [until timeIntervalSinceNow] > 0) {
			[[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
			if (finished && finished_at == nil) {
				finished_at = [NSDate date];
			}
			if (finished_at != nil && -[finished_at timeIntervalSinceNow] > 5) {
				break;
			}
		}
		if (!done && finished) {
			printf("probe: the session ended, but Core NFC did not call didInvalidateWithError: in 5 s\n");
		} else if (!done) {
			printf("probe: no result in %d s\n", seconds);
			[session invalidateSession];
		}
	}
	return 0;
}
