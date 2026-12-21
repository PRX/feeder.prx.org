import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = [
    "deliverySelect",
    "mappedSelect",
    "mappedLink",
    "ownShowOnly",
    "mappedOnly",
    "connectedOnly",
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
    const isMapped = route === "mapped" && this.hasMappedSelectTarget
    const delivery = isMapped ? this.mappedSelectTarget.value : route

    this.syncMappedSelect(isMapped)
    this.syncMappedLink(isMapped)

    this.setVisible(this.ownShowOnlyTargets, delivery === "own")
    this.setVisible(this.mappedOnlyTargets, isMapped)
    this.setVisible(this.connectedOnlyTargets, !this.disconnects(delivery))
    this.setVisible(this.deliverySettingsTargets, delivery !== "")
  }

  syncMappedSelect(isMapped) {
    if (!this.hasMappedSelectTarget) return

    const select = this.mappedSelectTarget
    const readOnly = this.hasDeliverySelectTarget && this.deliverySelectTarget.disabled
    select.disabled = !isMapped || readOnly

    // Keeps unsaved_controller's is-changed state in sync (clearing it when inactive,
    // and treating unset valueWas during connect as unchanged).
    const valueWas = select.dataset.valueWas
    const changed = isMapped && valueWas !== undefined && valueWas !== select.value
    select.classList.toggle("is-changed", changed)
  }

  syncMappedLink(isMapped) {
    if (!this.hasMappedLinkTarget) return

    const mappedOption = isMapped ? this.mappedSelectTarget.selectedOptions[0] : null
    this.mappedLinkTarget.href = mappedOption?.dataset.feedUrl || "#"
  }

  setVisible(elements, visible) {
    elements.forEach((el) => el.classList.toggle("d-none", !visible))
  }

  // Mirrors Apple::FeedSettings#disconnects?: saving any delivery but this
  // feed's own show removes its connection, except a public feed that stays
  // without delivery.
  disconnects(delivery) {
    const deliverable = this.hasDeliverySelectTarget
    const ownShow = delivery === "own"
    const delivering = delivery !== ""
    const changed = delivery !== this.deliveryWasValue

    return deliverable && !ownShow && (this.privateValue || delivering || changed)
  }
}
