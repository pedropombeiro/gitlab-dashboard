# frozen_string_literal: true

require "async/semaphore"

class FetchMergeRequestsService
  include Honeybadger::InstrumentationHelper

  include CacheConcern
  include HumanizeHelper
  include MergeRequestsHelper
  include MergeRequestsParsingHelper
  include MergeRequestsPipelineHelper

  # Result object wrapping the response and cache status
  FetchResult = Struct.new(:response, :freshly_fetched?)

  MAX_CONCURRENT_REQUESTS = 10

  attr_reader :author
  delegate :make_full_url, to: :gitlab_client

  def initialize(author)
    @author = author
  end

  def execute(type)
    cache_key = self.class.authored_mr_lists_cache_key(author, type)
    cache_existed = Rails.cache.exist?(cache_key)

    response = Rails.cache.fetch(cache_key, expires_in: MergeRequestsCacheService.cache_validity) do
      raw_response =
        case type
        when :open
          gitlab_client.fetch_open_merge_requests(author).tap do |response|
            enrich_open_merge_requests(merge_requests_from_response(response.response.data, type))
          end
        when :merged
          gitlab_client.fetch_merged_merge_requests(author)
        end

      raw_response.response.data.tap do |response|
        response.updated_at = raw_response.updated_at
        response.request_duration = raw_response.request_duration
        response.next_update_at = MergeRequestsCacheService.cache_validity.after(raw_response.updated_at)
        response.next_scheduled_update_at =
          if type == :open
            mrs = merge_requests_from_response(response, type)
            if any_mwps_pipelines?(mrs)
              1.minute.from_now
            elsif any_running_pipelines?(mrs)
              5.minutes.from_now
            else
              30.minutes.from_now
            end
          else
            30.minutes.from_now
          end
      end
    end

    # Return result object with response and cache status
    FetchResult.new(response: response, freshly_fetched?: !cache_existed)
  end

  def parse_dto(response, type)
    issues_by_iid = []
    if response && response.errors.nil?
      issues_by_iid = merge_requests_from_response(response, type).then { |mrs| issues_from_merge_requests(mrs) }
    end

    ::UserDto.new(response, author, type, issues_by_iid)
  end

  private

  def gitlab_client
    @gitlab_client ||= GitlabClient.new
  end

  def merge_requests_from_response(response, type)
    return [] unless response.user

    case type
    when :open
      response.user.openMergeRequests.nodes
    when :merged
      response.user.mergedMergeRequests.nodes
    end
  end

  def any_mwps_pipelines?(merge_requests)
    merge_requests
      .filter(&:autoMergeEnabled)
      .filter_map(&:headPipeline)
      .any? { |pipeline| pipeline.status == "PENDING" || (pipeline.startedAt.present? && pipeline.finishedAt.nil?) }
  end

  def any_running_pipelines?(merge_requests)
    merge_requests
      .filter_map(&:headPipeline)
      .any? { |pipeline| pipeline.status == "PENDING" || (pipeline.startedAt.present? && pipeline.finishedAt.nil?) }
  end

  # Each stage fills independent fields, so run them concurrently. The shared semaphore
  # bounds the total number of in-flight GitLab requests across all stages.
  def enrich_open_merge_requests(merge_requests)
    Sync do |task|
      [
        -> { fill_reviewers_info(merge_requests) },
        -> { fill_project_milestone(merge_requests) },
        -> { fill_linked_work_items(merge_requests) },
        -> { fill_approval_state(merge_requests) }
      ].map { |stage| task.async { stage.call } }.map(&:wait)
    end
  end

  def request_limiter
    @request_limiter ||= Async::Semaphore.new(MAX_CONCURRENT_REQUESTS)
  end

  def issues_from_merge_requests(merge_requests)
    issue_iids = merge_request_issue_iids(merge_requests).uniq

    Rails.cache.fetch(self.class.project_issues_cache_key(issue_iids), expires_in: MergeRequestsCacheService.cache_validity) do
      gitlab_client.fetch_issues(issue_iids)
    end.response&.data&.compact.to_h { |issue| [issue.iid, issue] }
  end

  def fill_project_milestone(open_merge_requests)
    project_full_paths = open_merge_requests.filter_map { |mr| mr.project.webUrl }.uniq

    project_versions = Sync do
      project_full_paths.map do |project_full_path|
        request_limiter.async do
          Rails.cache.fetch(self.class.project_version_cache_key(project_full_path), expires_in: PROJECT_VERSION_VALIDITY) do
            gitlab_client.fetch_project_version(project_full_path).tap do |v|
              Rails.logger.info "#{project_full_path} = #{v}"
            end
          end
        end
      end.map(&:wait)
    end

    project_versions_hash = project_full_paths.zip(project_versions).to_h

    open_merge_requests.flat_map { |mr| mr.project }.each do |project|
      project[:version] = project_versions_hash[project.webUrl]
    end
  end

  def fill_linked_work_items(merge_requests)
    mrs_without_branch_iid = merge_requests.reject { |mr| issue_iid_from_branch(mr.sourceBranch) }
    return if mrs_without_branch_iid.empty?

    Sync do
      mrs_without_branch_iid.map do |mr|
        request_limiter.async do
          mr.linkedWorkItems =
            Rails.cache.fetch(self.class.linked_work_items_cache_key(mr), expires_in: LINKED_WORK_ITEMS_VALIDITY) do
              gitlab_client.fetch_linked_work_items(mr.project.fullPath, mr.iid) || []
            end
        end
      end.map(&:wait)
    end
  end

  def fill_approval_state(open_merge_requests)
    unapproved_mrs = open_merge_requests.reject(&:approved)
    return if unapproved_mrs.empty?

    Sync do
      unapproved_mrs.map do |mr|
        request_limiter.async do
          mr.approvalState =
            Rails.cache.fetch(self.class.approval_state_cache_key(mr), expires_in: APPROVAL_STATE_VALIDITY) do
              gitlab_client.fetch_approval_state(mr.project.fullPath, mr.iid)
            end
        end
      end.map(&:wait)
    end
  end

  def fill_reviewers_info(open_merge_requests)
    reviewer_usernames = open_merge_requests.flat_map { |mr| mr.reviewers.nodes.map(&:username) }.uniq

    reviewers_info = Sync do
      reviewer_usernames.map do |reviewer_username|
        request_limiter.async do
          Rails.cache.fetch(self.class.reviewer_cache_key(reviewer_username), expires_in: REVIEWER_VALIDITY) do
            gitlab_client.fetch_reviewer(reviewer_username)
          end
        end
      end.map(&:wait)
    end

    reviewers_hash =
      reviewers_info
        .filter_map { |response| response.response.data.user }
        .to_h { |reviewer| [reviewer.username, reviewer] }

    open_merge_requests.flat_map { |mr| mr.reviewers.nodes }.each do |reviewer|
      reviewer_info = reviewers_hash[reviewer.username]
      next if reviewer_info.nil?

      reviewer.table.reverse_merge!(reviewer_info.table)
    end
  end
end
