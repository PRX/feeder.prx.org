import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = [
    "deliverySelect",
    "mappedSelect",
    "ownShowOnly",
    "mappedOnly",
    "connectedOnly",
    "mappedLink",
    "deliverySettings",
  ]

  static values = { private: Boolean, deliveryWas: String }

  connect() {
    this.sync()
  }

  // The delivery select picks the route (blank, "own", or "mapped"); when
  // mapped, the second select holds the public feed's binding id and URL.
  sync() {
    // The default feed has no delivery section, so no delivery to choose.
    const route = this.hasDeliverySelectTarget ? this.deliverySelectTarget.value : ""
    const mapped = route === "mapped" && this.hasMappedSelectTarget
    const option = mapped ? this.mappedSelectTarget.selectedOptions[0] : null
    const delivery = mapped ? option.value : route
    const feedUrl = option?.dataset.feedUrl
    const disconnects = this.disconnects(delivery)

    if (this.hasMappedSelectTarget) {
      const readOnly = this.hasDeliverySelectTarget && this.deliverySelectTarget.disabled
      this.mappedSelectTarget.disabled = !mapped || readOnly
      const valueWas = this.mappedSelectTarget.dataset.valueWas
      const mappedChanged = mapped && valueWas !== undefined && valueWas !== this.mappedSelectTarget.value
      this.mappedSelectTarget.classList.toggle("is-changed", mappedChanged)
    }

    this.ownShowOnlyTargets.forEach((el) => el.classList.toggle("d-none", delivery !== "own"))
    this.mappedOnlyTargets.forEach((el) => el.classList.toggle("d-none", !mapped))
    this.connectedOnlyTargets.forEach((el) => el.classList.toggle("d-none", disconnects))
    this.deliverySettingsTargets.forEach((el) => el.classList.toggle("d-none", delivery === ""))

    if (this.hasMappedLinkTarget) {
      this.mappedLinkTarget.href = feedUrl || "#"
    }
  }

  // Mirrors Apple::FeedSettings#disconnects?: saving any delivery but this
  // feed's own show removes its connection, except a public feed that stays
  // without delivery.
  disconnects(delivery) {
    if (!this.hasDeliverySelectTarget || delivery === "own") return false

    return this.privateValue || delivery !== "" || delivery !== this.deliveryWasValue
  }
}
