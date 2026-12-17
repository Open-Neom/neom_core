//For fun and professionally
enum ActivityFeedType {
  notDetermined,
  like,
  comment,
  commentLike,
  reply,
  mention,
  follow,
  itemmate,
  event,
  goingEvent,
  request,
  sentRequest,
  eventInvitationRequest,
  collectiveInvitationRequest,
  acceptedRequest,
  declinedRequest,
  eventFulfilled,
  reaction,
  // Blog related
  newBlogPost,
  // Game related
  gameInvitation,
  gameInvitationAccepted,
  gameInvitationDeclined,
  // Release approval related
  releaseApprovalRequest,
  releaseApproved,
  releaseRejected,
  // Global notifications
  newRelease,
  // Tipping
  tip,
  // Social sharing
  repost,
  // Achievements
  achievementUnlocked,
  // Stories
  storyReaction,
  storyReply,
  // Live streaming
  liveSessionStarted,
  // Communities
  communityInvite,
  // Scheduled posts
  scheduledPostPublished,
  // Shop / marketplace
  shopSale,
  // Physical / POS book sale credited to author wallet
  physicalSale,
  // Royalties (ERP payout to author)
  royaltyPaid,
}
