require "test_helper"

describe Youtube::CredentialPolicy do
  let(:account_id) { 123 }
  let(:credential) { build_stubbed(:youtube_credential, account_id: account_id) }

  def token(scopes, authorized_account_id = account_id)
    StubToken.new(authorized_account_id, scopes)
  end

  it "authorizes reads in the credential account" do
    assert Youtube::CredentialPolicy.new(token("feeder:read-private"), credential).show?
    refute Youtube::CredentialPolicy.new(token("feeder:read-private", 456), credential).show?
  end

  it "authorizes writes in the credential account" do
    assert Youtube::CredentialPolicy.new(token("feeder:podcast-edit"), credential).create?
    assert Youtube::CredentialPolicy.new(token("feeder:podcast-edit"), credential).update?
    assert Youtube::CredentialPolicy.new(token("feeder:podcast-edit"), credential).destroy?
    refute Youtube::CredentialPolicy.new(token("feeder:read-private"), credential).create?
    refute Youtube::CredentialPolicy.new(token("feeder:read-private"), credential).destroy?
    refute Youtube::CredentialPolicy.new(token("feeder:podcast-edit", 456), credential).create?
  end

  it "scopes credentials to readable accounts" do
    readable = create(:youtube_credential, account_id: 123)
    create(:youtube_credential, account_id: 456)

    result = Youtube::CredentialPolicy::Scope.new(token("feeder:read-private"), Youtube::Credential.all).resolve

    assert_equal [readable], result
  end
end
