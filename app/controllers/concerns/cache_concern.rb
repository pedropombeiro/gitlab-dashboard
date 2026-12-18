# frozen_string_literal: true

module CacheConcern
  extend ActiveSupport::Concern

  USER_CACHE_VALIDITY = 1.day
  MR_CACHE_VALIDITY = 5.minutes
  REVIEWER_VALIDITY = 30.minutes
  MONTHLY_GRAPH_CACHE_VALIDITY = 3.hours
  # Stats for completed months rarely change, so they can be cached much longer than the current month.
  COMPLETED_MONTH_STATS_CACHE_VALIDITY = 1.week
  GROUP_REVIEWERS_CACHE_VALIDITY = 1.hour
  PROJECT_VERSION_VALIDITY = 6.hours
  LINKED_WORK_ITEMS_VALIDITY = 30.minutes
  APPROVAL_STATE_VALIDITY = 30.minutes

  LOCATION_VERSION = "v3"
  MONTHLY_MERGE_REQUEST_STATS_VERSION = "v3"

  class_methods do
    def user_cache_key(username)
      "#{redis_namespace}/user_info/#{user_info_version}/#{user_hash(username)}"
    end

    def location_info_cache_key(location)
      "#{redis_namespace}/location/#{LOCATION_VERSION}/#{calculate_hash(location)}"
    end

    def location_timezone_name_cache_key(location)
      "#{redis_namespace}/location/#{LOCATION_VERSION}/#{calculate_hash(location)}/timezone_name"
    end

    def project_issues_cache_key(issues)
      issue_iids = issues.map { |issue| issue.values.join("/") }.sort
      "#{redis_namespace}/issues/#{project_issues_version}/#{calculate_hash(*issue_iids)}"
    end

    def reviewer_cache_key(username)
      "#{redis_namespace}/reviewer_info/#{reviewer_info_version}/#{user_hash(username)}"
    end

    def project_version_cache_key(project_full_path)
      "#{redis_namespace}/project_version/#{calculate_hash(project_full_path)}"
    end

    def linked_work_items_cache_key(merge_request)
      "#{redis_namespace}/linked_work_items/#{linked_work_items_version}/" \
        "#{calculate_hash(merge_request.project.fullPath, merge_request.iid, merge_request.updatedAt)}"
    end

    def approval_state_cache_key(merge_request)
      reviewer_approvals = merge_request.reviewers.nodes.map { |r| "#{r.username}:#{r.mergeRequestInteraction&.approved}" }.sort
      "#{redis_namespace}/approval_state/#{approval_state_version}/" \
        "#{calculate_hash(merge_request.project.fullPath, merge_request.iid, merge_request.updatedAt,
          merge_request.approvalsLeft, *reviewer_approvals)}"
    end

    def authored_mr_lists_cache_key(user, type)
      "#{redis_namespace}/merge_requests/#{merge_requests_version}/authored_#{type}_list/#{user_hash(user)}"
    end

    def monthly_merged_mr_stats_cache_key(user, month)
      "#{redis_namespace}/merge_requests/#{monthly_merge_request_stats_version}/monthly_merged/" \
        "#{user_hash(user)}/#{month.strftime("%Y-%m")}"
    end

    def monthly_merged_mr_stats_cache_validity(month)
      if month.beginning_of_month == Date.current.beginning_of_month
        MONTHLY_GRAPH_CACHE_VALIDITY
      else
        COMPLETED_MONTH_STATS_CACHE_VALIDITY
      end
    end

    def last_authored_mr_lists_cache_key(user, type)
      "#{redis_namespace}/merge_requests/#{merge_requests_version}/last_authored_#{type}_list/#{user_hash(user)}"
    end

    def group_reviewers_cache_key(group_full_path)
      "#{redis_namespace}/group/#{calculate_hash(group_full_path)}/reviewers/#{group_reviewers_version}"
    end

    private

    def redis_namespace
      @redis_namespace ||= ENV.fetch("REDIS_NAMESPACE", "gitlab_dashboard")
    end

    def value_as_string(obj)
      case obj
      when GraphQL::Client::OperationDefinition
        obj.document.to_query_string
      else
        obj.to_s
      end
    end

    def calculate_hash(*args)
      value =
        if args.many?
          args.map { |arg| Digest::SHA256.hexdigest(value_as_string(arg)) }.join
        else
          value_as_string(args.first) || ""
        end

      Digest::SHA256.hexdigest(value)[0..15]
    end

    def user_hash(username)
      calculate_hash(username&.downcase || Rails.application.credentials.gitlab_token || "Anonymous")
    end

    def user_info_version
      @user_info_version ||= calculate_hash(GitlabClient::UserQuery, GitlabClient::CurrentUserQuery)
    end

    def reviewer_info_version
      @reviewer_info_version ||= calculate_hash(GitlabClient::ReviewerQuery)
    end

    def linked_work_items_version
      @linked_work_items_version ||= calculate_hash(GitlabClient::MergeRequestLinkedWorkItemsQuery)
    end

    def approval_state_version
      @approval_state_version ||= calculate_hash(GitlabClient::MergeRequestApprovalStateQuery)
    end

    def project_issues_version
      @project_issues_version ||= calculate_hash(GitlabClient::ProjectIssuesQuery)
    end

    def merge_requests_version
      @merge_requests_version ||= calculate_hash(
        GitlabClient::OpenMergeRequestsQuery,
        GitlabClient::ReviewerQuery,
        GitlabClient::MergedMergeRequestsQuery
      )
    end

    def monthly_merge_request_stats_version
      @monthly_merge_request_stats_version ||=
        calculate_hash(MONTHLY_MERGE_REQUEST_STATS_VERSION, GitlabClient::MonthlyMergeRequestsQuery)
    end

    def group_reviewers_version
      @group_reviewers_version ||= calculate_hash(GitlabClient::GroupReviewersQuery)
    end
  end
end
