import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["channelSelect", "connectedOnly", "frame"]

  static values = { url: String }

  // The options only apply once a channel is chosen. Playlists belong to a
  // channel, so a new one reloads them with nothing selected.
  sync() {
    const credentialId = this.channelSelectTarget.value

    this.connectedOnlyTargets.forEach((el) => el.classList.toggle("d-none", credentialId === ""))

    if (credentialId !== "" && this.hasFrameTarget) {
      const category = this.frameTarget.querySelector("[name$='[category_id]']")
      const params = new URLSearchParams({
        credential_id: credentialId,
        playlist_id: "",
        category_id: category?.value || "",
      })
      this.frameTarget.src = `${this.urlValue}?${params}`
    }
  }
}
