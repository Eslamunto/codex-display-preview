"""Test a paired iPhone with an isolated Tailscale project or a local cache check."""
import argparse
import base64
from contextlib import contextmanager
import json
import os
import plistlib
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
from xml.parsers.expat import ExpatError


ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "ios/DerivedData/install-bluetooth/Build/Products/Debug-iphoneos/CodexDisplay.app"


def device_bundle(config):
    """Match the physical build without embedding any developer's app ID."""
    if not config.exists():
        return "app.codexdisplay"
    entries = [line.split("//", 1)[0].strip() for line in config.read_text().splitlines()]
    ids = [line.partition("=")[2].strip() for line in entries
           if line.partition("=")[0].strip() == "CODEX_DISPLAY_BUNDLE_ID"]
    if len(ids) != 1 or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", ids[0]):
        raise SystemExit("Set one valid CODEX_DISPLAY_BUNDLE_ID in ios/Local.xcconfig.")
    return ids[0]


BUNDLE = device_bundle(ROOT / "ios/Local.xcconfig")
# Keep the physical suite explicit. The connection test uses only a generated
# image. Other checks use in-process fixtures and never start phone sensors.
CASES = (
    "PhoneBridgeTests/testPrivateDemoRoundTrip",
    "LensCardTests/testShortReplyPreservesWordsAndRemovesHiddenLayoutControls",
    "LensCardTests/testExactFitNeedsNoContinuationCue",
    "LensCardTests/testLongReplyStopsBeforeTheNextWordAndPointsToThePhone",
    "LensCardTests/testCountWideGlyphsAndKeepEmojiIntact",
    "LensCardTests/testUnboundedGraphemeAndLongIdentifierDoNotOverflowOrSuggestAPartialCode",
    "SpokenReplyTests/testAutomaticPreviewEndsAtAWordAndIncludesThePhoneCueWithinTheLimit",
    "SpokenReplyTests/testExactLimitNeedsNoCue",
    "SpokenReplyTests/testManualReadSpeaksTheWholeAnswerWithOneSessionAndTiming",
    "SpokenReplyTests/testStopOrInterruptionDiscardsTheRemainderAndLateCallbacks",
    "SpokenReplyTests/testChangedHeadsetBlocksNextChunkEvenBeforeRouteNotification",
    "SpokenReplyTests/testNoExternalMixedOrMissingRouteCanReceivePhoneAudio",
    "SpokenReplyTests/testPhoneRouteMustMatchAtSubmissionActivationAndWhileSpeaking",
    "DelayedReplyTests/testRequiringHeadphonesWithdrawsPendingPhoneConsent",
    "DelayedReplyTests/testRequiringHeadphonesStopsOngoingPhoneSpeech",
    "DelayedReplyTests/testQueuedRemovalWithdrawsPendingReplyBeforeTheActorCallback",
    "DelayedReplyTests/testQueuedResetBeforeNewSubmissionKeepsFreshPlaybackConsent",
    "PairInviteTests/testValidLANInvitesOnlyPrefillThePinnedAddress",
    "PairInviteTests/testTailnetInviteStillNeedsAPinAndSeparatePairingCode",
    "PairInviteTests/testTailscaleRequiresPinnedHTTPSIncludingRestoredCredentials",
    "PairInviteTests/testRejectsInvalidHostsPortsPinsAndEmbeddedData",
    "PairInviteTests/testRejectsExtraFieldsAndAlternateRoutes",
    "PairingFlowTests/testFreshPairingDoesNotReadAnOrphanedReceiptAfterInterruptedForget",
    "PairingFlowTests/testOldReceiptCannotCrossASecondPairingEvenAfterColdLaunch",
    "PairingFlowTests/testLegacyPairingStillRecoversItsExistingReceipt",
    "PairingFlowTests/testBackgroundBeforePairReplyDiscardsAndRevokesOnlyTheLateCredential",
    "PairingFlowTests/testCleanupFailureRequiresRevocationOnMacWithoutSavingOrRetrying",
    "PairingFlowTests/testCancelledTapAndDuplicateTapCannotSendTwice",
    "PairingFlowTests/testSuspendedPairDoesNotSubmitEvenAfterReturningToForeground",
    "PairingFlowTests/testStoreFailureRevokesBeforeRetry",
    "PairingFlowTests/testPairFailuresStayPrivateAndRetryOnlyOnExplicitSubmission",
    "PairingFlowTests/testMalformedReplacementDisarmsPreviouslyValidInvitation",
    "PairingFlowTests/testNewLinkEvenWithSameAddressRequiresFreshCodeAndTap",
    "PairingFlowTests/testDismissOrBackgroundClearsCodeAndDisarmsDelayedTap",
    "PairingFlowTests/testLinkWhilePairingOrPairedDoesNotChangeMacOrDraft",
    "PairingFlowTests/testFinishingEditingUnchangedFieldsKeepsTheConfirmedTapValid",
    "PairingFlowTests/testManualAddressDisplaysOnlyValidatedFingerprints",
    "PairingFlowTests/testCodeRequiresExactlyEightASCIIDigits",
    "RevokingTests/testRevocationBlocksSubmissionRefreshAndDuplicateDelete",
    "RevokingTests/testRevocationInvalidatesApprovalEvenWhenTheSameReviewReturns",
    "RevokingTests/testNewPairingRequiresFreshReviewEvenForSameProject",
    "DelayedReplyTests/testBackgroundDropsDraftAndRequiresFreshReviewAfterOfflineResume",
    "DelayedReplyTests/testApprovalCompletedInBackgroundRecoversOnRelaunchWithoutReplay",
    "DelayedReplyTests/testRejectionAfterBackgroundAndResumeCannotRestorePrivateDraft",
    "DelayedReplyTests/testPreBackgroundLookupCannotRestoreReviewAfterOfflineResume",
    "DelayedReplyTests/testRecoveredIdenticalDraftRejectsPreOutageApproval",
    "DelayedReplyTests/testRecoveredDraftRejectsOldCancelButton",
    "DelayedReplyTests/testFreshCancelStillStopsRecoveredDraft",
    "DelayedReplyTests/testForegroundedDraftRejectsPreBackgroundDecline",
    "DelayedReplyTests/testReconnectingCannotApproveBeforeFreshLookup",
    "DelayedReplyTests/testManualRefreshCannotApproveBeforeFreshLookup",
    "DelayedReplyTests/testCancelledManualLookupCannotStrandAPendingTask",
    "DelayedReplyTests/testTextOnlyReviewRejectsALatePhoto",
    "DelayedReplyTests/testReviewedFrameCannotBeReplacedBeforeSubmission",
    "DelayedReplyTests/testRemovingReviewedFrameDoesNotAuthorizeTextOnlySend",
    "DelayedReplyTests/testReattachingSameImageRequiresNewReview",
    "DelayedReplyTests/testReturningToPreviousProjectRequiresNewFrameReview",
    "DelayedReplyTests/testIdleChangeRemovesOldAnswerAndInvalidatesReviewEvenAfterRestoration",
    "DelayedReplyTests/testSameProjectIDRenamedAndRestoredNeedsFreshReview",
    "DelayedReplyTests/testReorderingProjectsKeepsSelectionAndReview",
    "DelayedReplyTests/testRestoredConnectionRequiresNewRequestReview",
    "DelayedReplyTests/testLateIdleFailureCannotDisconnectNewerSuccessfulCheck",
    "DelayedReplyTests/testLateListingCannotRestoreRevokedAccess",
    "DelayedReplyTests/testResumeWaitsForCurrentMacStatusBeforeShowingConnected",
    "DelayedReplyTests/testPendingDecisionRemainsVisibleAsUnknownOnResumeUntilReceipt",
    "DelayedReplyTests/testUntrustedListingsDisableSendAndKeepFaultTextPrivate",
    "DelayedReplyTests/testAmbiguousProjectListPreservesPendingIDUntilVerifiedLookup",
    "ReceiptTests/testFixtureDomainsAreReusedOnlyAfterCleanup",
    "ReceiptTests/testInvalidAnswerCannotRetireReceiptOrSpeakProgress",
    "ReceiptTests/testPendingOrCancelledTasksCannotCarryAnswersOrReviews",
    "ReceiptTests/testFailureAndCompletionCannotContradictTheirPayloads",
    "ReceiptTests/testRelaunchCannotRecoverAnotherAllowedProjectOrTask",
    "ReceiptTests/testMissingRequestChecksumCannotTurnScopedQuestionIntoFileReview",
    "ReceiptTests/testAskOnlyCannotBecomeAFileReviewAfterRelaunch",
    "ReceiptTests/testIncompleteOrMisdirectedApprovalCannotOpenReview",
    "ReceiptTests/testChangedApprovalCannotReplaceOriginalAfterRestart",
    "ReceiptTests/testDraftCannotCompleteBeforeApprovalOrAfterDecline",
    "ReceiptTests/testLostApprovalRequiresExactDestinationAndContentsAcrossRelaunch",
    "ReceiptTests/testPartialTaskPostDoesNotClaimSuccess",
    "ReceiptTests/testUnrecognizedWriteFaultCannotForgetAReceiptOrDisplayUpstreamText",
    "LiveProposalTests/testIncompleteCompletionStaysOutOfLiveUntilVerified",
    "DelayedReplyTests/testProjectSwitchDuringOfflineReadingKeepsTheSelectedCard",
    "DelayedReplyTests/testChangingProjectInvalidatesCameraReview",
    "DelayedReplyTests/testDelayedAnswerKeepsSubmittedSourceAndNewSelection",
    "FieldProbeTests/testShortCaptureHasDistinctSamplesWhileBaselineIsSlow",
    "FieldProbeTests/testDelayedTicksSampleEachDueIntervalOnceWithoutReplayingMissedProbes",
    "FieldProbeTests/testChangingMacWithoutProbesExcludesAnOtherwiseClearTrial",
    "FieldProbeTests/testAlreadyRunningCaptureCannotSupplyABeforeSample",
    "FieldProbeTests/testDuplicateAndExcessRequestsAreBoundedAndInterruptedSamplesStayInTheirTrial",
    "FieldProbeTests/testChecksAreOptInAndMissingMacIsSeparateFromAnUnexpectedResponse",
    "FieldProbeTests/testNetworkRoundTripInvalidatesAProbeEvenWhenTheFinalPathMatches",
    "FieldProbeTests/testRemovedAudioDeviceStaysInItsTrialWithoutDeviceDetails",
    "FieldProbeTests/testMacProbeRequiresPositiveHealthJSONAtRequestedPath",
    "FieldProbeTests/testInternetProbeRejectsCaptivePortalWithHTTP200",
    "FieldProbeTests/testFirstFrameFromPretrialOpeningDoesNotTimeThisTrial",
    "FieldProbeTests/testInFlightCameraProbeMarksPhaseChangeOnlyAfterDispatch",
    "TrialTimingTests/testFailedQuestionCannotSupplyReplyTimingForRetry",
    "TrialTimingTests/testUpdatedTranscriptCannotMoveAnEarlierQuestionIntoTheTrial",
    "TrialTimingTests/testFreshQuestionAfterFailureTimesOnlyTheFirstReplyTranscript",
    "FieldMediaTests/testPlainTrialReportsNeitherImagesNorRTP",
    "FieldMediaTests/testPreparedImageAndLateRTPStaySeparateInOriginalTrial",
    "FieldMediaTests/testMissingRTPSampleIsUnavailableEvenWithUsageReceipt",
    "FieldMediaTests/testExplicitZeroRTPRemainsMeasuredWithoutUsageReceipt",
    "FieldMediaTests/testEndingDuringCallRejectsLateTrafficAndReceipt",
    "FieldMediaTests/testClearingPendingReportDiscardsLateMediaUpdates",
    "FieldMediaTests/testMissingSampleAndDuplicateReceiptCannotHideAnActiveCall",
    "TrialComparisonTests/testMatchedReportExcludesOpaqueDeviceValues",
    "TrialComparisonTests/testMediansUseOnlyMeasuredTimesAndPreserveZero",
    "TrialComparisonTests/testTwoMinuteRunsMatchOnlyAfterRatingAndKeepActualDuration",
    "TrialComparisonTests/testEarlyFinishAndOldRatingCannotChangeANewMeasurement",
    "TrialComparisonTests/testTimerCannotConfirmUsageOrCloseAnActiveCall",
    "TrialComparisonTests/testCaptureBeforeFirstRouteSampleCannotCountAsStableWiFi",
    "TrialComparisonTests/testVoiceOnlyQuestionsDoNotTimeVideoAcrossSharingIntervals",
    "TrialComparisonTests/testQuestionOnFreshVideoCanReceiveAnAnswerAfterVideoStops",
    "GlassesTests/testPhoneBatteryRequiresValidUnpluggedReadings",
    "GlassesTests/testChargingDuringTrialDoesNotContaminateNextTrial",
    "TrialComparisonTests/testRouteAndCameraChangesSurviveTimelineEviction",
    "TrialComparisonTests/testMatchedTrialsRequireTheSameSetupAndElapsedSeconds",
    "TrialComparisonTests/testFailuresUnknownPathsAndIncompleteResultsStayOutOfMedians",
    "TrialComparisonTests/testVoiceStillNeedsAnActiveCallAndBothFinalMeasurements",
    "TrialComparisonTests/testVoiceStillMustBeRequestedAndSelectedDuringLive",
    "TrialComparisonTests/testVideoNeedsAFreshSharedFrameAndCompletedCall",
    "TrialComparisonTests/testLossAndRecoveryOrFailedAttemptExcludeAnOtherwiseClearResult",
    "TrialComparisonTests/testQuestionBeforeVideoSharingDoesNotTimeASharedFrame",
    "TrialComparisonTests/testActiveCaptureAndPretrialCallsArePartialAndHistoryIsBounded",
    "GlassesTests/testLateTrafficAndUnavailableReceiptsNeverMoveBetweenTrials",
    "GlassesTests/testTrialEndingDuringAnActiveCallDoesNotKeepMeasuring",
    "GlassesTests/testFirmwareAcceptsReleaseNumbersAndRejectsPrivateText",
    "GlassesTests/testGlassesBatteryRequiresOneContinuousConnection",
    "BridgePolicyTests/testMixedTrialOnlyEstimatesCostOnceEveryCallIsConfirmed",
    "BridgePolicyTests/testPinnedLiveRestoresAsMacEvenWithoutPreferences",
    "BridgePolicyTests/testUnpinnedLivePreservesStoredRouteAndLegacyChoice",
    "BridgePolicyTests/testMacAuthorizationCannotBeReusedForLive",
    "NativeVideoTests/testSyntheticVideoStopsAndRestartsWithoutOpeningSensors",
    "PhonePermissionTests/testSharingRejectsPhoneFramesQueuedWhilePrivateOrUnderPreviousConsent",
    "PhonePermissionTests/testPhoneSamplesRequireVerifiableCaptureTimeForVideo",
    "PhonePermissionTests/testStaleCaptureRetryStaysOutOfMatchedTrials",
    "PhonePermissionTests/testVoiceTrialUsesTheTapEvenIfSelectionFinishesAfterConnection",
    "PhonePermissionTests/testStaleShareRetryStaysOutOfMatchedTrials",
    "PhonePermissionTests/testRevocationStopsSharingBeforeAnotherFrame",
    "PhonePermissionTests/testSilentFeedDetectsRevocationBeforeStallTimeout",
    "PhonePermissionTests/testRevocationPreventsTakingThePreview",
    "PhonePermissionTests/testRevocationPreventsStartingVideo",
    "PhonePermissionTests/testDismissedCaptureCannotAttachToNextRequest",
    "PhonePermissionTests/testRestoredPermissionRequiresFreshCaptureAndIgnoresLateCallbacks",
    "DelayedReplyTests/testHeadsetSwapAndReturnWithdrawsConsentForDelayedSpeech",
    "DelayedReplyTests/testReplacedHeadsetBlocksDelayedSpeechWithoutNotification",
    "DelayedReplyTests/testReconnectedHeadsetRequiresExplicitPlaybackForDelayedReply",
    "DelayedReplyTests/testInterruptionSilencesDelayedReply",
    "DelayedReplyTests/testUnchangedHeadsetPlaysDelayedReplyOnce",
    # Native local sessions use an intercepted offer, silent audio and generated pixels.
    "LiveRecoveryTests/testSessionMustStartBeforeCaptionsOrTaskProposals",
    "LiveRecoveryTests/testMalformedCloseStopsSharedVideoAndAllowsFreshRetry",
    "LiveRecoveryTests/testMalformedErrorStopsSharedVideoAndAllowsFreshRetry",
    "LiveRecoveryTests/testRemoteChannelLossStopsSharedVideoAndAllowsFreshRetry",
    "LiveRecoveryTests/testEndingCallBlocksStartUntilReceiptArrives",
    "LiveRecoveryTests/testLostReceiptReleasesStartWithoutRestartingMedia",
    "LiveRecoveryTests/testStopHonorsReceiptAlreadyQueuedOnClosingChannel",
    "LiveRecoveryTests/testBackgroundDuringVideoHonorsAlreadyQueuedReceipt",
    "LiveRecoveryTests/testStopWithoutQueuedReceiptNeverConfirmsInterimUsage",
    "LiveRecoveryTests/testInvalidReceiptEndsWaitWithoutInventingUsage",
    "LiveRecoveryTests/testSilentPeerTimesOutBeforeMicrophoneAndCanRetry",
    "LiveRecoveryTests/testStalledSessionCanBeCancelledBeforeStartAndRetried",
    "LiveProposalTests/testRepeatedLiveProposalRequiresFreshReviewAndAnswerConsent",
    "LiveProposalTests/testEndedCallCannotAuthorizeAnIdenticalLiveRequestOnRetry",
    "LiveProposalTests/testQueuedDeclineCannotDismissTheNextLiveProposal",
    "CallAudioTests/testBluetoothSetupRequiresBothHandsFreePortsBeforeEnablingMedia",
    "CallAudioTests/testInterruptionWhileWaitingForHandsFreeCannotReactivateAudio",
    "CallAudioTests/testMissingRequiredHeadsetOrMicrophoneNeverStartsMedia",
    "CallAudioTests/testStoppedPermissionCannotStartOrReportANewCallFailure",
    "CallAudioTests/testPermissionRejectsLostOrReplacedHeadsetWithoutNotification",
    "CallAudioTests/testPermissionCannotOutliveRemovalInterruptionOrReset",
    "CallAudioTests/testRemovalDuringSetupBlocksLateStartEvenAfterReconnect",
    "CallAudioTests/testFirstRouteCheckRejectsSwapAfterPreparation",
    "CallAudioTests/testActiveInputOrHeadsetChangeStopsAudioUntilRetry",
    "CallAudioTests/testInterruptionStopsPlaybackWithoutAutomaticResume",
    "CallAudioTests/testPhoneCallAdoptsAndProtectsFirstHeadset",
    "CallAudioTests/testOnlyVerifiedHandsFreeTransitionCanChangeHeadsetDuringPreparation",
    "CallAudioTests/testUnchangedRoutePlaysUntilExplicitStop",
    "DictationRouteTests/testRemovalDuringHandsFreeActivationCannotAuthorizeRecording",
    "DictationRouteTests/testResetImmediatelyRejectsWordsEvenBeforeTheMainActorHandlesIt",
    "DictationRouteTests/testOnlyConfirmedHandsFreeTransitionMayChangeOutputDuringDictationSetup",
    "DictationRouteTests/testChangedInputCannotContributeWordsBeforeRouteNotification",
    "DictationRouteTests/testPhoneDictationRechecksHeadsetAfterPermissionWithoutNotification",
    "DictationRouteTests/testRemovalDuringSpeechPermissionCancelsEvenAfterSameHeadsetReconnects",
    "DictationRouteTests/testInterruptionDuringSpeechPermissionPreventsDictation",
    "DictationRouteTests/testLateMicrophoneDenialAfterStopDoesNotReportAnError",
    "DictationRouteTests/testReplacingMicOrHeadsetStopsDictationAndLateResultsCannotAffectRetry",
    "DictationRouteTests/testUnchangedRouteAllowsPartialAndFinalResults",
    "PlaybackRouteTests/testQueuedRemovalCannotCancelExplicitRetryOnAnotherHeadset",
    "PlaybackRouteTests/testQueuedInterruptionOrResetCannotCancelFreshTap",
    "PlaybackRouteTests/testQueuedRemovalBlocksSubmittedAudioBeforeItsCallbackAndAllowsFreshSubmission",
    "PlaybackRouteTests/testDisconnectDuringActivationNeverQueuesSpeechOnTheReturnedRoute",
    "PlaybackRouteTests/testDelayedPlaybackUsesSubmittedRouteEvenAfterEligibilityCheck",
    "PlaybackRouteTests/testAudioNotificationsSeparateCategoryChangesRemovalAndReset",
    "PlaybackRouteTests/testCancelledUtteranceEndsOnlyItsOwnPlayback",
    "PlaybackRouteTests/testHeadsetReplacementDuringActivationBlocksPlayback",
    "PlaybackRouteTests/testRemovalStopsActiveSpeechEvenIfHeadsetReturnedBeforeCallback",
    "PlaybackRouteTests/testPlaybackStartRechecksTheOutputBeforeRecordingTiming",
    "PlaybackRouteTests/testExplicitPhonePlaybackRemainsAvailableAndCannotResumeOnInterruption",
    "ReconnectTests/testDeclineAfterReviewRecordsCancellationWithoutAnotherResult",
    "ReconnectTests/testProjectListNotFoundPreservesPendingReceiptUntilReconnect",
    "ReconnectTests/testUnknownTaskRoutePreservesPendingReceiptUntilReconnect",
    "ReconnectTests/testMissingTaskLookupClearsPendingIDWithWarning",
    "ReconnectTests/testProjectUnavailableRejectsSubmissionWithoutLeavingPendingID",
    "ReconnectTests/testLateReviewAndDeclineStayOutOfNextTrial",
    "ReconnectTests/testSpokenReplyOnlyTimesCurrentUtteranceOnceAfterPlaybackStarts",
)
APPROVAL_CASE = "PhoneBridgeTests/testPrivateDemoApprovalRecovery"
OUTAGE_CASE = "PhoneBridgeTests/testPrivateDemoDuringListenerOutage"
REVIEW_OUTAGE_CASE = "PhoneBridgeTests/testPrivateDemoReviewDuringListenerOutage"
RETENTION_CASE = "DiagnosticRetentionTests/testOnDeviceReportClear"
DD = ROOT / ".build/physical-smoke"


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def launch_denied(error):
    # CoreDevice can wrap a FrontBoard error under NSUnderlyingError. Match
    # structured descriptions only. Localized messages may contain private data.
    if isinstance(error, list):
        return any(launch_denied(item) for item in error)
    if not isinstance(error, dict):
        return False
    domain = status(error.get("domain"))
    code = error.get("code")
    details = error.get("userInfo")
    if type(code) is int and isinstance(details, dict):
        reason = details.get("BSErrorCodeDescription")
        if isinstance(reason, dict):
            reason = reason.get("string")
        if (domain, code, reason) in (
            ("fbsopenapplicationserviceerrordomain", 1, "RequestDenied"),
            ("fbsopenapplicationerrordomain", 3, "Security"),
        ):
            return True
    return any(launch_denied(item) for item in error.values())


def device(*args):
    timeout = "180" if args[:3] == ("device", "install", "app") else "60"
    failure = "Xcode device operation failed. Check the developer connection and unlock the phone."
    try:
        result = subprocess.run(
            ["xcrun", "devicectl", *args, "--quiet", "--timeout", timeout, "--json-output", "-"],
            capture_output=True,
        )
        data = json.loads(result.stdout)
        check(isinstance(data, dict), failure)
        if result.returncode or data.get("error"):
            if args[:3] == ("device", "process", "launch") and launch_denied(data.get("error")):
                raise SystemExit("iOS denied launch. Open Codex Display on the unlocked iPhone and "
                                 "check for a verification prompt. The cause is unconfirmed.")
            raise SystemExit(failure)
        check(isinstance(data.get("result", {}), dict), failure)
        return data.get("result", {})
    except (OSError, ValueError, RecursionError):
        raise SystemExit(failure) from None


def status(value):
    # devicectl also emits an enum as {"connected": {}} on some Xcode versions.
    if isinstance(value, dict) and len(value) == 1:
        value = next(iter(value))
    return value.lower() if isinstance(value, str) else ""


def hardware(phone):
    return (phone.get("properties") or {}).get("hardware") or phone.get("hardwareProperties") or {}


def eligible(phone, wireless=False):
    hw = hardware(phone)
    link = (phone.get("properties") or {}).get("connection") or phone.get("connectionProperties") or {}
    transports = ("usb", "wired", "localnetwork") if wireless else ("usb", "wired")
    return (all(isinstance(v, str) and v.strip() for v in (phone.get("identifier"), hw.get("udid")))
            and status(hw.get("productFamily") or hw.get("deviceType")) == "iphone"
            and status(hw.get("fidelity") or hw.get("reality")) == "physical"
            and status(link.get("transportType")) in transports
            and status(link.get("pairingState")) == "paired"
            and status(link.get("state") or link.get("tunnelState")) == "connected")


def completed_counts(text):
    rows = [line for line in text.splitlines() if line.lstrip().startswith("CVCompleted")]
    check(len(rows) == 1, "Missing or ambiguous iPhone retention count.")
    count = r"(0|[1-9][0-9]{0,3})"
    match = re.fullmatch(f"CVCompleted files={count} caches={count} preferences={count} temporary={count}", rows[0])
    check(match, "Unreadable completed task counts.")
    total, caches, preferences, temporary = map(int, match.groups())
    # RestartCache charges at least the three root directories against the entry limit.
    check(0 < total == caches + preferences + temporary and total + 3 <= 1024,
          "Inconsistent completed task counts.")
    return total, caches, preferences, temporary


def retention_counts(text):
    sample = r"([0-9]{1,7}(?:,[0-9]{1,7}){11})"
    rows = [line for line in text.splitlines() if line.startswith("CVRetention")]
    check(len(rows) == 1, "No unique on-device count summary. Do not copy SDK logs for troubleshooting.")
    match = re.fullmatch("CVRetention start=" + sample + " before=" + sample + " after=" + sample, rows[0])
    check(match, "Unreadable on-device counts.")
    counts = [tuple(map(int, row.split(","))) for row in match.groups()]
    for files, nearby, distinct, direct, known, matched, missing, other, devices, opaque, isolated, fields in counts:
        check(0 < files <= 32 and distinct <= nearby and bool(distinct) == bool(nearby)
              and direct + missing + other <= nearby and known + opaque <= devices and fields <= isolated <= opaque
              and matched <= min(known, distinct) and (known, devices) == (counts[0][4], counts[0][8])
              and devices > 0, "Unexpected on-device counts.")
    return counts


def continuity_counts(text, initial_files, final_files, prior):
    rows = [line for line in text.splitlines() if line.startswith("CVContinuity")]
    check(len(rows) == 1, "No unique continuity summary.")
    match = re.fullmatch(r"CVContinuity old=([0-9]{1,2}) saved=([0-9]{1,2}) prior=([0-9]{1,2}(?:,[0-9]{1,2}){4})",
                         rows[0])
    check(match, "Unreadable continuity counts.")
    counts = tuple(map(int, ",".join(match.groups()).split(",")))
    old, saved, total, same, appended, changed, missing = counts
    check(old <= initial_files and same + appended + changed <= initial_files
          and same + appended + changed + missing == total
          and ((prior is None and 0 < saved <= final_files and total == 0)
               or (prior is not None and saved == 0 and total == prior)), "Inconsistent continuity counts.")
    return counts


def outage_times(phone, bridge, *, review=False):
    fields = (r"^CVReviewOutage offlineMs=([0-9]{1,6}) recheckedMs=([0-9]{1,6})\r?$" if review
              else r"^CVOutage detectedMs=([0-9]{1,6}) recoveredMs=([0-9]{1,6})\r?$")
    times = re.findall(fields, phone, re.M)
    label = "REVIEW_OUTAGE_MS" if review else "OUTAGE_MS"
    outage = re.findall("^" + label + r"=([0-9]{1,6})\r?$", bridge, re.M)
    check(len(times) == 1 and len(outage) == 1, "Missing or duplicate outage measurements.")
    detected, recovered = map(int, times[0])
    duration = int(outage[0])
    # Clocks are independent. Durations start at different events.
    check(0 < detected < recovered and duration >= 22000, "Invalid offline or recovery measurements.")
    return duration, detected, recovered


def check_retention(phone, dest, plan, info):
    try:
        _run_retention(phone, dest, plan, info)
    except (OSError, plistlib.InvalidFileException, KeyError, TypeError, ValueError):
        # Do not expose local file paths, plist values or raw tool output.
        raise SystemExit("Retention check incomplete. Verify the signed app, test plan and local storage.") from None


@contextmanager
def private_plan(plan, info, environment):
    config = plistlib.loads(plan.read_bytes())
    target = config["DisplayTests"]
    check(target["TestHostBundleIdentifier"] == BUNDLE and target["IsAppHostedTestBundle"],
          "Unexpected iPhone test host.")
    host = plistlib.loads((plan.parent / "Debug-iphoneos/CodexDisplay.app/Info.plist").read_bytes())
    check(all(host[key] == info[key] for key in ("CFBundleIdentifier", "CFBundleVersion",
                                               "CFBundleShortVersionString", "MWDAT"))
          and host["MWDAT"]["Analytics"]["OptOut"] is True, "Test host differs from the installed build.")
    variables = target.setdefault("EnvironmentVariables", {})
    check(not {"CV_RETENTION_CHECK", "CV_RETENTION_KEY", "CV_RETENTION_STEP", "CV_PHONE_FIXTURE"}.intersection(variables),
          "Regenerate the PhoneProbe plan without prior test inputs.")
    if "CV_RETENTION_CHECK" in environment:
        # Override only this host's NSArgumentDomain. Leave saved preferences untouched.
        args = target.setdefault("CommandLineArguments", [])
        check(isinstance(args, list) and "-deferGlassesAtLaunch" not in args, "Unexpected launch arguments.")
        args.extend(["-deferGlassesAtLaunch", "YES"])
    variables.update(environment)
    # Keep __TESTROOT__ unchanged and dispose of both the private plan
    # and any partial Xcode result, including on launch failure.
    with tempfile.TemporaryDirectory(prefix="display-xctest-") as work, \
            tempfile.NamedTemporaryFile(dir=plan.parent, suffix=".xctestrun") as temporary:
        plistlib.dump(config, temporary)
        temporary.flush()
        yield Path(temporary.name), Path(work)


def _run_retention(phone, dest, plan, info):
    launched = False
    prior = None
    key = base64.b64encode(secrets.token_bytes(32)).decode("ascii")
    try:
        for attempt in (1, 2):
            environment = {"CV_RETENTION_CHECK": "1", "CV_RETENTION_STEP": str(attempt), "CV_RETENTION_KEY": key}
            with private_plan(plan, info, environment) as (temporary, work):
                check(not device("device", "info", "lockState", "--device", phone).get("passcodeRequired", True),
                      "Unlock the iPhone before the retention check.")
                print(f"Checking SDK counts on iPhone launch {attempt} of 2…", flush=True)
                launched = True
                try:
                    test = subprocess.run([
                        "xcodebuild", "test-without-building", "-xctestrun", temporary, "-destination", dest,
                        "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
                        "-resultBundlePath", work / f"launch-{attempt}.xcresult",
                        "-only-testing:DisplayTests/" + RETENTION_CASE,
                    ], cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=150)
                except subprocess.TimeoutExpired:
                    raise SystemExit("The retention test timed out.") from None
                text = test.stdout.decode(errors="replace")
                if test.returncode or not re.search(
                        r"Test Case .*" + re.escape(RETENTION_CASE.replace("/", " ")) + r"\]' passed", text):
                    # Never forward a whole failure line or its surrounding console data.
                    reasons = {
                        "Expected an isolated local test launch.": "Check launch arguments and test environment.",
                        "No stable initial SDK sample.": "Initial cache unavailable or changing.",
                        "No valid previous test sample.": "Continuity marker invalid or missing.",
                        "Expected first DAT configuration in this process.": "DAT already active or unavailable.",
                        "Missing paired roster or stable configured sample.": "Roster or configured cache unavailable.",
                        "No nonempty baseline saved.": "Could not save the continuity marker.",
                    }
                    reason = next((summary for marker, summary in reasons.items() if marker in text),
                                  "Check the paired test device and SDK log availability.")
                    raise SystemExit("Retention check failed or skipped. " + reason)
                samples = retention_counts(text)
                continuity = continuity_counts(text, samples[0][0], samples[-1][0], prior)
                old, prior, total, same, appended, changed, missing_files = continuity
                for stage, counts in zip(("Before DAT configure", "Before report clear", "After report clear"), samples):
                    files, nearby, distinct, direct, known, matched, missing, other, devices, opaque, isolated, fields = counts
                    print(f"{stage} · logs {files} · UUIDs near labels {nearby} · "
                          f"distinct nearby {distinct} · direct values {direct} · known {known} · matched {matched} · "
                          f"missing values {missing} · other labels {other} · devices {devices} · "
                          f"raw without recognized token {opaque - isolated} · isolated elsewhere {isolated - fields} · "
                          f"opaque fields {fields}", flush=True)
                print(f"Files created over an hour before configuration {old}")
                if attempt == 2:
                    print(f"Across launches · prior nonempty {total} · unchanged {same} · appended {appended} · "
                          f"changed {changed} · missing {missing_files}")
    finally:
        if launched:
            restore_app(phone, info)
    print("Report clearing verified twice. Missing matches are inconclusive. File age does not date individual values.")


def verify_installed(phone, info):
    installed = device("device", "info", "apps", "--device", phone, "--bundle-id", BUNDLE).get("apps")
    check(isinstance(installed, list) and len(installed) == 1 and isinstance(installed[0], dict)
          and installed[0].get("bundleIdentifier") == BUNDLE
          and installed[0].get("bundleVersion") == info["CFBundleVersion"]
          and installed[0].get("version") == info["CFBundleShortVersionString"],
          "Install the matching Bluetooth build before this test.")
    return installed[0]


def check_running(phone, info, installed):
    url = installed.get("url")
    build = info["CFBundleVersion"]
    # An existing signed build may still be on the phone until the next owner-approved update.
    name = info.get("CFBundleExecutable")
    check(name in ("CodexDisplay", "CodexVision") and isinstance(url, str) and url.startswith("file:///")
          and url.rstrip("/").endswith("/" + name + ".app")
          and isinstance(build, str) and re.fullmatch(r"[0-9]{1,9}", build),
          "Could not verify the installed Codex Display executable.")
    executable = url.rstrip("/") + "/" + name
    processes = device("device", "info", "processes", "--device", phone).get("runningProcesses")
    failure = ("Could not confirm Codex Display is running. Open it on the unlocked iPhone, "
               "check for a verification prompt and try --check-running again.")
    check(isinstance(processes, list) and all(isinstance(p, dict) for p in processes), failure)
    matches = [p.get("processIdentifier") for p in processes if p.get("executable") == executable]
    check(len(matches) == 1 and type(matches[0]) is int and matches[0] > 1
          and sum(p.get("processIdentifier") == matches[0] for p in processes) == 1, failure)
    print(f"Verified build {build} is running on the iPhone.")


def restore_app(phone, info, *, terminate_existing=False):
    # Called during cleanup. Keep a pending test failure or interrupt primary.
    pending = sys.exc_info()[0] is not None
    stage = "Could not confirm signed app restoration."
    try:
        device("device", "install", "app", "--device", phone, APP)
        verify_installed(phone, info)
        stage = "Signed app restored and verified. Relaunch failed."
        options = ("--terminate-existing",) if terminate_existing else ()
        device("device", "process", "launch", "--device", phone, *options, BUNDLE)
        print("Restored and opened the signed app.")
    except SystemExit as error:
        if not pending:
            raise SystemExit(f"{stage} {error}") from None
        print(stage, error, file=sys.stderr)


def verify_case_results(returncode, cases, text):
    # A pre-launch failure can leave every case unreported. Keep the summary
    # in the exception so it cannot interleave buffered output with restoration.
    completed = {
        f"{suite}/{method}" for suite, method in re.findall(
            r"^Test Case '-\[(?:DisplayTests\.)?(\w+) (\w+)\]' passed\b", text, re.M)
    }
    missing = [case for case in cases if case not in completed]
    if not returncode and not missing:
        return
    passed = len(cases) - len(missing)
    lines = [f"Xcode recorded {passed} of {len(cases)} iPhone passes."]
    if not missing:
        lines.append("Xcode exited unsuccessfully after reporting the cases.")
    elif not passed:
        lines.append("Check whether the test host launched and whether iOS is asking for verification.")
    else:
        lines.append("No pass recorded for " + ", ".join(missing[:3]) + ".")
    # Only the fixed phases from PhoneBridgeTests may leave the private log.
    known = {
        "invitation", "unauthenticated access", "temporary phone pairing", "generated image",
        "initial acknowledgement", "recover review", "interrupted approval before delivery",
        "lost approval receipt", "review outage", "listener outage", "unavailable Mac",
        "malformed task receipts", "recover by ID", "revoke disposable pairing",
        "revoked task desk", "completed task retention",
    }
    phase = re.search(r"Physical check failed during ([a-zA-Z ]+), code (-?[0-9]{1,10})\.", text)
    if phase and phase[1] in known:
        lines.append(f"Physical check failed during {phase[1]}, code {phase[2]}.")
    raise SystemExit("\n".join(lines))


def finish_probe(bridge, tested, phone, info):
    # A failed bridge shutdown must not skip restoration of the signed app.
    try:
        if bridge.poll() is None:
            bridge.terminate()
            try:
                bridge.wait(timeout=10)
            except subprocess.TimeoutExpired:
                bridge.kill()
                bridge.wait(timeout=10)
    finally:
        if tested:
            restore_app(phone, info)


def run():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check-running", action="store_true",
                      help="Only check whether the matching installed app is running. "
                           "Do not build, install, launch or run tests.")
    mode.add_argument("--approval", action="store_true",
                      help="Run only the interrupted approval test. Save one draft in the temporary Demo.")
    mode.add_argument("--restart", action="store_true",
                      help="Force-stop a temporary test host at review and after declining. "
                           "Look for synthetic data on the iPhone and restore the original app.")
    mode.add_argument("--outage", action="store_true",
                      help="Stop only the disposable Tailscale listener for 22 seconds after a read-only submission. "
                           "Verify the phone detects the outage and automatically recovers without resending.")
    mode.add_argument("--review-outage", action="store_true",
                      help="Interrupt the temporary listener during file review. Check stale decisions "
                           "are ignored and decline the recovered proposal without writing a file.")
    mode.add_argument("--retention", action="store_true",
                      help="Compare local SDK files before configuration and around a synthetic report clear. "
                           "Relaunch twice. Do not create a bridge or submit a Codex task.")
    parser.add_argument("--wireless", action="store_true",
                        help="Also allow a connected, previously paired Xcode wireless tunnel. Demo still requires Tailscale.")
    args = parser.parse_args()
    cases, bridge_mode = CASES, "ask"
    if args.approval:
        cases, bridge_mode = (APPROVAL_CASE,), "draft"
    elif args.outage:
        cases, bridge_mode = (OUTAGE_CASE,), "outage"
    elif args.review_outage:
        cases, bridge_mode = (REVIEW_OUTAGE_CASE,), "review-outage"
    if args.retention:
        cases = (RETENTION_CASE,)
    selection = ["-only-testing:DisplayTests/" + case for case in cases]
    app = APP
    if args.check_running and not (app / "Info.plist").is_file():
        app = APP.with_name("CodexVision.app")
    check((app / "Info.plist").is_file(), "Run Install on iPhone.command with the default Bluetooth build first.")
    try:
        info = plistlib.loads((app / "Info.plist").read_bytes())
        check(info["CFBundleIdentifier"] == BUNDLE, "Check the app identifier in ios/Local.xcconfig.")
        phones = [p for p in device("list", "devices")["devices"] if eligible(p, wireless=args.wireless)]
        check(len(phones) == 1, "Connect exactly one paired iPhone to Xcode and unlock it."
              if args.wireless else "Connect exactly one trusted iPhone by USB and unlock it.")
        phone = phones[0]["identifier"]
        installed = verify_installed(phone, info)
    except (OSError, plistlib.InvalidFileException, ExpatError, AttributeError, KeyError, TypeError, ValueError):
        raise SystemExit("Could not verify the local build and paired iPhone.") from None
    if args.check_running:
        return check_running(phone, info, installed)
    os.chdir(ROOT)
    os.umask(0o077)
    udid = hardware(phones[0])["udid"]
    check(subprocess.run(["codesign", "--verify", "--deep", "--strict", APP], capture_output=True).returncode == 0,
          "The normal app signature could not be verified.")
    profile = subprocess.run(["security", "cms", "-D", "-i", APP / "embedded.mobileprovision"], capture_output=True)
    check(profile.returncode == 0 and udid in plistlib.loads(profile.stdout).get("ProvisionedDevices", []),
          "The signed build does not include the selected device.")
    dest = "platform=iOS,id=" + udid
    if args.restart:
        import iphone_restart
        return iphone_restart.run(ROOT, phone, dest, info, device,
                                  lambda: restore_app(phone, info, terminate_existing=True))
    print("Building the app-hosted iPhone test with the existing profile…", flush=True)
    build = subprocess.run([
        "xcodebuild", "-quiet", "-project", "ios/CodexDisplay.xcodeproj", "-scheme", "PhoneProbe",
        "-configuration", "Debug", "-destination", dest, "-derivedDataPath", DD,
        "CODE_SIGN_STYLE=Automatic", "DEVELOPMENT_TEAM=" + info["MWDAT"]["TeamID"],
        "-parallel-testing-enabled", "NO", *selection, "build-for-testing",
    ], capture_output=True)
    check(build.returncode == 0, "Unable to build PhoneProbe. Check the signing profile and Xcode project.")
    runs = list((DD / "Build/Products").glob("PhoneProbe_iphoneos*.xctestrun"))
    check(len(runs) == 1, "Expected a single PhoneProbe test plan.")
    check(not device("device", "info", "lockState", "--device", phone).get("passcodeRequired", True),
          "Unlock the iPhone before launching the test.")
    if args.retention:
        return check_retention(phone, dest, runs[0], info)
    with tempfile.TemporaryDirectory(prefix="display-phone-") as folder:
        directory = Path(folder)
        project = directory / "Demo"
        project.mkdir()
        marker = "Pebble " + secrets.token_hex(6)
        welcome = project / "Welcome.md"
        welcome.write_text("The project marker is " + marker + ".\n")
        pairing = directory / "pair"
        output = directory / "output"
        tested = False
        with output.open("wb") as log:
            bridge = subprocess.Popen([
                "node", "server/test/phone-probe.mjs", project, pairing, bridge_mode,
            ], stdin=subprocess.PIPE, stdout=log, stderr=subprocess.DEVNULL)
        try:
            for _ in range(200):
                if (pairing.exists() and output.stat().st_size) or bridge.poll() is not None:
                    break
                time.sleep(0.05)
            address = re.search(r"^https://100\.[0-9.]+:18787#[0-9a-f]{64}$", output.read_text(), re.M)
            check(address and pairing.exists(), "Check Tailscale and the separate test port 18787.")
            fixture = json.dumps({"address": address.group(), "code": pairing.read_text(),
                                  "marker": marker, "approval": args.approval or args.review_outage,
                                  "outage": args.outage or args.review_outage})
            with private_plan(runs[0], info, {"CV_PHONE_FIXTURE": fixture}) as (plan, work):
                print("Running a synthetic card and a disposable project through real Codex…", flush=True)
                tested = True
                try:
                    test = subprocess.run([
                        "xcodebuild", "test-without-building", "-xctestrun", plan, "-destination", dest,
                        "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
                        "-resultBundlePath", work / "check.xcresult", *selection,
                    ], cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=280)
                except subprocess.TimeoutExpired:
                    raise SystemExit("The iPhone test timed out.") from None
            text = test.stdout.decode(errors="replace")
            verify_case_results(test.returncode, cases, text)
            bridge.communicate(input=b"verify", timeout=15)
            check(bridge.returncode == 0, "Unexpected task or recovery counts on the isolated Mac.")
            check(not pairing.exists() and welcome.read_text() == "The project marker is " + marker + ".\n",
                  "Unexpected file change or unused one-time invitation.")
            total, caches, preferences, temporary = completed_counts(text)
            print(f"Completed task · no exact matches in {total} files checked on device "
                  f"· caches {caches} · preferences {preferences} · temporary {temporary}", flush=True)
            extras = set(project.iterdir()) - {welcome}
            if args.review_outage:
                check(not extras, "The review outage check changed the project.")
                duration, detected, recovered = outage_times(text, output.read_text(), review=True)
                print(f"PASS · test port refused connections across {duration / 1000:.1f} s. "
                      f"From the first observed review the phone reported offline at {detected / 1000:.1f} s "
                      f"and reverified it at {recovered / 1000:.1f} s. Stale approvals ignored, "
                      "one decline, no draft saved and pairing revoked.", flush=True)
            elif args.outage:
                check(not extras, "The outage check changed the project.")
                duration, detected, recovered = outage_times(text, output.read_text())
                print(f"PASS · test port refused connections across {duration} ms. Phone detected offline at "
                      f"{detected} ms and recovered the original task at {recovered} ms after acknowledgment. "
                      "One read-only turn and revocation.", flush=True)
            elif args.approval:
                check(len(extras) == 1, "Expected one new file after approval.")
                draft = extras.pop()
                check(re.fullmatch(r"CodexDisplay-[a-f0-9-]{36}\.md", draft.name)
                      and not draft.is_symlink() and draft.is_file(), "Unexpected draft destination.")
                content = draft.read_text().lower()
                check(marker.lower() in content and "rain jacket" in content, "Unexpected draft contents.")
                print("PASS · iPhone approval recovered after four TLS drops. One verified draft and revocation.",
                      flush=True)
            else:
                check(not extras, "The read-only check changed the project.")
                check(output.read_text().splitlines().count("CVReceipts malformed=2 recovered=1") == 1,
                      "Missing malformed reads or recovery of the verified task.")
                print("Recovery · two malformed reads ignored · one original completion verified")
                check(output.read_text().splitlines().count("CVRevoked denied=3 writes=0") == 1,
                      "The revoked pairing did not pass all three read checks with zero writes.")
                print("Revoked pairing · direct, idle and resumed reads denied · zero write attempts")
                timing = re.search(r"^CVLoopback stopUs=([0-9]{1,10}) gapUs=([0-9]{1,10}) lastDeliveryUs=([0-9]{1,10})\r?$",
                                   text, re.M)
                if timing:
                    print(f"Video loopback · longest stop {timing[1]} µs · longest main actor interval {timing[2]} µs · "
                          f"latest frame after detach {timing[3]} µs")
                else:
                    print("Video loopback passed. Xcode did not forward the timing line.")
                print(f"PASS · {len(cases)} iPhone checks including two TLS drops, one real Codex turn and revocation.",
                      flush=True)
        finally:
            finish_probe(bridge, tested, phone, info)


if __name__ == "__main__":
    run()
