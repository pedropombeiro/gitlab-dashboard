# frozen_string_literal: true

class HealthController < Rails::HealthController
  rescue_from(Exception) do |exception|
    log_failure(exception)
    render_down
  end

  def show
    DatabaseHealthCheckService.new.call
    render_up
  end

  private

  def log_failure(exception)
    Rails.logger.error("Health check failed: #{exception.class}: #{exception.message}")
  rescue IOError, SystemCallError
    # Avoid masking the 500 health check response if logging fails (e.g., disk full)
  end
end
