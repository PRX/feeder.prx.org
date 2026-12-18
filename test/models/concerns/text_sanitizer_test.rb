require "test_helper"

class TestSanitizer
  include TextSanitizer
end

class TextSanitizerTest < ActiveSupport::TestCase
  let(:model) { TestSanitizer.new }
  let(:text) do
    "<!-- Sorry! --><p>my</p>" \
    "     <b>dog & cat</b> <a href=\"/\">ate</a><span>" \
    "<div>my</div>" \
    "</span><script>homework</script>"
  end

  it "scrubs all tags" do
    assert_equal model.sanitize_text_only(text), "my\ndog & cat ate\nmy"
  end

  it "leaves ampersands alone" do
    assert_equal model.sanitize_text_only("Us & Them"), "Us & Them"
  end

  it "scrubs all but links" do
    r = "my\ndog &amp; cat <a href=\"/\">ate</a>\nmy"
    assert_equal model.sanitize_links_only(text), r
  end

  it "writes links out as text" do
    html = '<p>See <a href="https://prx.org/a">the show</a>, <a href="https://prx.org">https://prx.org</a>, ' \
      '<a href="/relative">here</a> & <a href="mailto:me@prx.org">me</a></p><script>x</script>'
    assert_equal "See the show (https://prx.org/a), https://prx.org, here & me (me@prx.org)", model.sanitize_text_with_links(html)
    assert_nil model.sanitize_text_with_links("")
  end

  it "keeps lists and breaks as text" do
    html = "<div>One<br>Two<br><br><br>Three</div><h2>Steps</h2><ul><li>First</li><li>Second</li></ul>" \
      '<ol><li>Open</li><li><a href="https://prx.org/b">Close</a>.</li></ol><blockquote>Done</blockquote>'
    text = "One\nTwo\n\nThree\n\nSteps\n\n* First\n* Second\n\n1. Open\n2. Close (https://prx.org/b).\n\nDone"

    assert_equal text, model.sanitize_text_with_links(html)
  end

  it "adds space near some tags" do
    t = "0<p>1</p>2<br>3<br />4<br/>5<div>6</div>7"
    assert_equal model.add_newlines_to_tags(t), "0\n<p>1</p>\n2\n<br>3\n<br>4\n<br>5\n<div>6</div>\n7"
  end

  it "adds space for removed tags" do
    t = " 0<p>1</p>2<br>3<br />4<br/>5<div> 6 </div>7 "
    assert_equal model.sanitize_links_only(t), "0\n1\n2\n3\n4\n5\n6\n7"
  end

  it "scrubs all but white listed" do
    r = '<p>my</p> <b>dog &amp; cat</b> <a href="/">ate</a><span><div>my</div></span>'
    assert_equal model.sanitize_white_list(text), r
  end

  it "white lists tables" do
    text = "<table>\n<thead></thead>\n<tbody>\n<tr>\n<th></th>\n<td></td>\n</tr>\n" \
      "<caption></caption>\n</tbody>\n<tfoot></tfoot>\n</table>"
    assert_equal model.sanitize_white_list(text), text
  end

  it "cleans up white space" do
    text = " text, \r \n \r more\n     \ntext, and \r   words\n \n \r\r \n"
    assert_equal model.clean_whitespace(text), "text,\n\nmore\n\ntext, and\nwords"
  end

  it "gets a clean URL filename" do
    text = "https://example.com/dir/my%20file%20name%20with%20spaces%20and%20&%20symbols.mp3"
    assert_equal model.clean_url_filename(text), "my file name with spaces and & symbols.mp3"
  end
end
