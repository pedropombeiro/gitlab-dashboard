# frozen_string_literal: true

require "rails_helper"

RSpec.describe "routes for health check", type: :routing do
  it "routes /up to the health controller" do
    expect(get("/up")).to route_to("health#show")
  end

  it "preserves the rails_health_check route helper" do
    expect(rails_health_check_path).to eq("/up")
  end
end
