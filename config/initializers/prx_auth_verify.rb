Rails.application.config.to_prepare do
  PrxAuth::Rails::SessionsController.prepend(Module.new do
    private

    def validate_token(token)
      cert = Rack::PrxAuth::Certificate.new("https://#{id_host}/api/v1/certs")
      validator = Rack::PrxAuth::AuthValidator.new(token, cert, id_host)
      if validator.token_issuer_matches? && validator.valid?
        validator.claims.with_indifferent_access
      else
        {}.with_indifferent_access
      end
    end
  end)
end
