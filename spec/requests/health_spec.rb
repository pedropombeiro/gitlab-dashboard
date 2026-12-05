# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Health", type: :request do
  describe "GET /up" do
    context "when the database check succeeds" do
      it "returns 200 OK with green HTML" do
        get "/up"

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/html")
        expect(response.body).to include("background-color: green")
      end

      it "allows non-browser clients such as curl" do
        get "/up", headers: {"User-Agent" => "curl/8.7.1"}

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("background-color: green")
      end

      it "returns JSON status when requested as JSON" do
        get "/up", headers: {"Accept" => "application/json"}

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("application/json")
        expect(response.parsed_body).to include("status" => "up")
      end
    end

    context "when the database check fails" do
      let(:error) do
        DatabaseHealthCheckService::CheckError.new(
          "primary",
          ActiveRecord::StatementInvalid.new("PG::DiskFull: ERROR: No space left on device")
        )
      end

      before do
        service = instance_double(DatabaseHealthCheckService)
        allow(DatabaseHealthCheckService).to receive(:new).and_return(service)
        allow(service).to receive(:call).and_raise(error)
      end

      it "returns 500 with red HTML, logs the error, and does not leak details" do
        allow(Rails.logger).to receive(:error)

        get "/up"

        expect(response).to have_http_status(:internal_server_error)
        expect(response.media_type).to eq("text/html")
        expect(response.body).to include("background-color: red")
        expect(response.body).not_to include("No space left on device")
        expect(Rails.logger).to have_received(:error).with(
          a_string_including("Health check failed:", "primary", "No space left on device")
        )
      end

      it "returns 500 with JSON status when requested as JSON" do
        allow(Rails.logger).to receive(:error)

        get "/up", headers: {"Accept" => "application/json"}

        expect(response).to have_http_status(:internal_server_error)
        expect(response.media_type).to eq("application/json")
        expect(response.parsed_body).to include("status" => "down")
      end

      it "still returns 500 with red HTML if logging fails due to disk full" do
        allow(Rails.logger).to receive(:error).and_raise(Errno::ENOSPC, "No space left on device")

        get "/up"

        expect(response).to have_http_status(:internal_server_error)
        expect(response.body).to include("background-color: red")
      end
    end
  end
end
