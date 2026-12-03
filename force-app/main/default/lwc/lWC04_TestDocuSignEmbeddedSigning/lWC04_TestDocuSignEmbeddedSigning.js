import { LightningElement, api, track } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';

export default class LWC04_TestDocuSignEmbeddedSigning extends LightningElement {

    // 'Preview' = the envelope is saved as a DocuSign DRAFT (never sent) and opened in the
    // recipient preview, so the loan team can review the documents but cannot sign them.
    channel = 'Preview';
    @api recordId;

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    startTime;

    handleClick() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.startTime = performance.now(); // Record start time

        sendEnvelope({ recordId: this.recordId, channel: this.channel })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                return getRecipientPreviewUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((previewUrl) => {
                // Calculate total time taken
                const endTime = performance.now();
                this.processingTime = ((endTime - this.startTime) / 1000).toFixed(2);

                this.loadingSpinner = false;
                const previewWindow = window.open(previewUrl, '_blank');
                if (previewWindow) {
                    previewWindow.focus();
                } else {
                    this.showToast('Pop-up blocked', 'Allow pop-ups for Salesforce to open the DocuSign preview.', 'warning');
                }
            })
            .catch((error) => {
                this.loadingSpinner = false;
                const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
                console.error('DocuSign preview error:', error);
                this.showToast('DocuSign error', message, 'error');
            });
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
