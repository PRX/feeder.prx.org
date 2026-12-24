# Google's API client logs every request at debug, with its Authorization
# header and the whole response, so it only gets to log from info up.
class GoogleApisLogger < SimpleDelegator
  def debug(*)
    true
  end

  def debug?
    false
  end
end

Google::Apis.logger = GoogleApisLogger.new(Rails.logger)
