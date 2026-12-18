# frozen_string_literal: true

require "rails_helper"

RSpec.describe FetchMergeRequestsService do
  describe "#enrich_open_merge_requests" do
    let(:service) { described_class.new("author") }
    let(:stages) { %i[fill_reviewers_info fill_project_milestone fill_linked_work_items fill_approval_state] }
    let(:requests_per_stage) { described_class::MAX_CONCURRENT_REQUESTS }

    it "runs every stage while capping in-flight requests across all stages" do
      running = 0
      peak = 0
      completed = 0

      stages.each do |stage|
        allow(service).to receive(stage) do
          Sync do
            requests_per_stage.times.map do
              service.send(:request_limiter).async do
                running += 1
                peak = [peak, running].max
                sleep 0.001
                completed += 1
              ensure
                running -= 1
              end
            end.map(&:wait)
          end
        end
      end

      service.send(:enrich_open_merge_requests, [])

      expect(completed).to eq(stages.size * requests_per_stage)
      expect(peak).to eq(described_class::MAX_CONCURRENT_REQUESTS)
    end
  end

  describe "#fill_linked_work_items", :with_cache do
    let(:service) { described_class.new("author") }
    let(:gitlab_client) { instance_double(GitlabClient) }
    let(:linked_work_items) { [OpenStruct.new(linkType: "CLOSES", workItem: OpenStruct.new(iid: "1"))] }
    let(:updated_at) { "2026-12-18T10:00:00Z" }

    def build_mr(updated_at)
      OpenStruct.new(
        iid: "42", sourceBranch: "some-feature", updatedAt: updated_at,
        project: OpenStruct.new(fullPath: "group/project")
      )
    end

    def fill(updated_at = self.updated_at)
      build_mr(updated_at).tap { |mr| service.send(:fill_linked_work_items, [mr]) }
    end

    before do
      allow(GitlabClient).to receive(:new).and_return(gitlab_client)
      allow(gitlab_client).to receive(:fetch_linked_work_items).and_return(linked_work_items)
    end

    it "reuses the cached linked work items for an unchanged merge request", :aggregate_failures do
      fill
      mr = fill

      expect(gitlab_client).to have_received(:fetch_linked_work_items).with("group/project", "42").once
      expect(mr.linkedWorkItems.map { |item| item.workItem.iid }).to eq(["1"])
    end

    it "refetches when the merge request was updated" do
      fill
      fill("2026-12-18T11:00:00Z")

      expect(gitlab_client).to have_received(:fetch_linked_work_items).twice
    end

    it "caches an empty result", :aggregate_failures do
      allow(gitlab_client).to receive(:fetch_linked_work_items).and_return(nil)

      fill
      mr = fill

      expect(gitlab_client).to have_received(:fetch_linked_work_items).once
      expect(mr.linkedWorkItems).to eq([])
    end

    it "does not cache errors", :aggregate_failures do
      call_count = 0
      allow(gitlab_client).to receive(:fetch_linked_work_items) do
        call_count += 1
        raise GitlabClient::RateLimitedError.allocate if call_count == 1

        linked_work_items
      end

      expect { fill }.to raise_error(GitlabClient::RateLimitedError)
      expect(fill.linkedWorkItems.size).to eq(1)
    end
  end

  describe "#fill_approval_state", :with_cache do
    let(:service) { described_class.new("author") }
    let(:gitlab_client) { instance_double(GitlabClient) }
    let(:approval_state) { OpenStruct.new(rules: [OpenStruct.new(name: "Backend", approved: false)]) }

    def build_mr(updated_at: "2026-12-18T10:00:00Z", approvals_left: 2, reviewer_approved: false)
      reviewer = OpenStruct.new(username: "rev", mergeRequestInteraction: OpenStruct.new(approved: reviewer_approved))
      OpenStruct.new(
        iid: "42", approved: false, approvalsLeft: approvals_left, updatedAt: updated_at,
        reviewers: OpenStruct.new(nodes: [reviewer]),
        project: OpenStruct.new(fullPath: "group/project")
      )
    end

    def fill(**)
      build_mr(**).tap { |mr| service.send(:fill_approval_state, [mr]) }
    end

    before do
      allow(GitlabClient).to receive(:new).and_return(gitlab_client)
      allow(gitlab_client).to receive(:fetch_approval_state).and_return(approval_state)
    end

    it "reuses the cached approval state for an unchanged merge request", :aggregate_failures do
      fill
      mr = fill

      expect(gitlab_client).to have_received(:fetch_approval_state).with("group/project", "42").once
      expect(mr.approvalState.rules.map(&:name)).to eq(["Backend"])
    end

    it "refetches when the merge request was updated" do
      fill
      fill(updated_at: "2026-12-18T11:00:00Z")

      expect(gitlab_client).to have_received(:fetch_approval_state).twice
    end

    it "refetches when approvals left changes" do
      fill
      fill(approvals_left: 1)

      expect(gitlab_client).to have_received(:fetch_approval_state).twice
    end

    it "refetches when a reviewer approves" do
      fill
      fill(reviewer_approved: true)

      expect(gitlab_client).to have_received(:fetch_approval_state).twice
    end

    it "caches a nil result", :aggregate_failures do
      allow(gitlab_client).to receive(:fetch_approval_state).and_return(nil)

      fill
      mr = fill

      expect(gitlab_client).to have_received(:fetch_approval_state).once
      expect(mr.approvalState).to be_nil
    end

    it "does not cache errors", :aggregate_failures do
      call_count = 0
      allow(gitlab_client).to receive(:fetch_approval_state) do
        call_count += 1
        raise GitlabClient::RateLimitedError.allocate if call_count == 1

        approval_state
      end

      expect { fill }.to raise_error(GitlabClient::RateLimitedError)
      expect(fill.approvalState).to eq(approval_state)
    end
  end

  describe "FetchResult" do
    subject(:result) { described_class::FetchResult.new(response: response, freshly_fetched?: freshly_fetched) }

    let(:response) { double("Response") }

    context "when data was freshly fetched from GitLab" do
      let(:freshly_fetched) { true }

      it "returns the response" do
        expect(result.response).to eq(response)
      end

      it "marks the result as freshly fetched" do
        expect(result.freshly_fetched?).to be true
      end
    end

    context "when data was returned from cache" do
      let(:freshly_fetched) { false }

      it "returns the response" do
        expect(result.response).to eq(response)
      end

      it "marks the result as not freshly fetched" do
        expect(result.freshly_fetched?).to be false
      end
    end
  end
end
