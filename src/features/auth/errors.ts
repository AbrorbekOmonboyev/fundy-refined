/**
 * Turns errors from Supabase (login or database) into a translation key,
 * so the message is shown in the visitor's language.
 */
import type { ParseKeys } from 'i18next';

type ErrorKey = Extract<ParseKeys, `errors.${string}`>;

const BY_CODE: Record<string, ErrorKey> = {
  // Login (Supabase Auth error codes)
  invalid_credentials: 'errors.invalidCredentials',
  email_not_confirmed: 'errors.emailNotConfirmed',
  user_already_exists: 'errors.userExists',
  email_exists: 'errors.userExists',
  weak_password: 'errors.weakPassword',
  same_password: 'errors.samePassword',
  current_password_required: 'errors.currentPassword',
  current_password_mismatch: 'errors.currentPassword',
  email_address_invalid: 'errors.invalidEmail',
  validation_failed: 'errors.invalidEmail',
  over_email_send_rate_limit: 'errors.rateLimit',
  over_request_rate_limit: 'errors.rateLimit',
  otp_expired: 'errors.linkExpired',
  flow_state_expired: 'errors.linkExpired',
  flow_state_not_found: 'errors.linkExpired',
  bad_code_verifier: 'errors.linkOtherBrowser',
  pkce_code_verifier_not_found: 'errors.linkOtherBrowser',
  signup_disabled: 'errors.signupDisabled',
  user_banned: 'errors.blocked',
  // Database functions (see supabase/migrations/*_functions.sql)
  account_has_activity: 'errors.accountHasActivity',
  account_is_admin: 'errors.accountIsAdmin',
  amount_below_minimum: 'errors.amountBelowMinimum',
  amount_above_maximum: 'errors.amountAboveMaximum',
  amount_above_remaining: 'errors.amountAboveRemaining',
  organizer_not_open: 'errors.organizerNotOpen',
  individual_cap_exceeded: 'errors.individualCap',
  amount_below_reward_price: 'errors.amountBelowRewardPrice',
  reward_sold_out: 'errors.rewardSoldOut',
  addon_needs_reward: 'errors.addonNeedsReward',
  reward_not_available_now: 'errors.rewardNotAvailableNow',
  reward_limit_per_backer: 'errors.rewardLimitPerBacker',
  cart_invalid: 'errors.cartInvalid',
  project_not_accepting_contributions: 'errors.projectClosed',
  cannot_back_own_project: 'errors.ownProject',
  cannot_review_own_project: 'errors.cannotReviewOwn',
  cannot_verify_self: 'errors.cannotVerifySelf',
  project_not_pending_review: 'errors.notPendingReview',
  project_not_funded: 'errors.projectNotFunded',
  evidence_too_short: 'errors.evidenceTooShort',
  milestone_already_submitted: 'errors.milestoneChanged',
  milestone_not_submitted: 'errors.milestoneChanged',
  registration_required_before_payout: 'errors.registrationBeforePayout',
  identity_not_confirmed: 'errors.identityNotConfirmed',
  registration_not_awaited: 'errors.registrationNotAwaited',
  registration_number_missing: 'errors.registrationNumberMissing',
  pledges_not_paid_yet: 'errors.pledgesNotPaidYet',
  pledge_payment_not_open: 'errors.pledgePaymentNotOpen',
  pledge_payment_closed: 'errors.pledgePaymentClosed',
  pledge_not_open: 'errors.pledgeNotOpen',
  contribution_not_found: 'errors.contributionNotFound',
  review_note_required: 'errors.reviewNoteRequired',
  account_blocked: 'errors.blocked',
  oneid_expired: 'errors.oneidExpired',
  oneid_other_account: 'errors.oneidOtherAccount',
  identity_in_use: 'errors.identityInUse',
  identity_already_confirmed: 'errors.identityAlreadyConfirmed',
  campaign_limit_reached: 'errors.campaignLimitReached',
  registration_number_changed: 'errors.registrationNumberChanged',
  registration_locked: 'errors.registrationLocked',
  project_not_editable: 'errors.projectNotEditable',
  owner_blocked: 'errors.ownerBlocked',
  not_signed_in: 'errors.notSignedIn',
  too_many_messages: 'errors.rateLimit',
  donation_only: 'errors.donationOnly',
  not_a_fund: 'errors.notAFund',
  tip_invalid: 'errors.tipInvalid',
  tip_only_for_donations: 'errors.tipInvalid',
  receipt_not_yours: 'errors.receiptUpload',
  file_not_in_project_folder: 'errors.fileNotInProjectFolder',
  too_many_receipts: 'errors.tooManyReceipts',
  spent_amount_invalid: 'errors.spentInvalid',
};

export function errorKey(error: unknown): ErrorKey {
  if (!error || typeof error !== 'object') return 'errors.generic';
  const e = error as { code?: string; message?: string; name?: string; status?: number };
  if (e.code && BY_CODE[e.code]) return BY_CODE[e.code];
  if (e.message && BY_CODE[e.message]) return BY_CODE[e.message]; // database functions raise the key as the message
  if (e.name === 'AuthRetryableFetchError' || e.message === 'Failed to fetch' || e.status === 0)
    return 'errors.network';
  return 'errors.generic';
}
