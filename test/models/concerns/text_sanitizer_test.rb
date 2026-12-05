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

  it "cleans up file names" do
    text = "dir/my file name with spaces and & symbols.mp3"
    assert_equal model.clean_filename(text), "my_file_name_with_spaces_and_symbols.mp3"
  end

  it "transliterates file names" do
    text = "my file name with spaces and & symbols and ümlauts.wav  "
    assert_equal model.clean_filename(text), "my_file_name_with_spaces_and_symbols_and_umlauts.wav"
  end

  it "cleans a URL filename" do
    text = "https://example.com/dir/my%20file%20name%20with%20spaces%20and%20&%20symbols.mp3"
    assert_equal model.clean_url_filename(text), "my_file_name_with_spaces_and_symbols.mp3"
  end
end
