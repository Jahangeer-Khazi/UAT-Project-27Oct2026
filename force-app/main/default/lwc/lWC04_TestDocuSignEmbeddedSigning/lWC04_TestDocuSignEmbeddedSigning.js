import { LightningElement, api, track } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import LightningConfirm from 'lightning/confirm';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';
import getCustomerEmailDetails from '@salesforce/apex/EmbeddedSigningController.getCustomerEmailDetails';
import sendEnvelopeToCustomerEmail from '@salesforce/apex/EmbeddedSigningController.sendEnvelopeToCustomerEmail';

export default class LWC04_TestDocuSignEmbeddedSigning extends LightningElement {

    // 'Preview' = the envelope is saved as a DocuSign DRAFT (never sent) and opened in the
    // recipient preview, so the loan team can review the documents but cannot sign them.
    channel = 'Preview';
    @api recordId;

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    @track resultLabel;
    startTime;

    // ---------- Preview Documents ----------
    handleClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channel })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Preview (draft, not sent)';
                return getRecipientPreviewUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((previewUrl) => {
                this.stopProcessing();
                const previewWindow = window.open(previewUrl, '_blank');
                if (previewWindow) {
                    previewWindow.focus();
                } else {
                    this.showToast('Pop-up blocked', 'Allow pop-ups for Salesforce to open the DocuSign preview.', 'warning');
                }
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Send to Customer by Email ----------
    async handleSendEmail() {
        let customer;
        try {
            this.loadingSpinner = true;
            customer = await getCustomerEmailDetails({ recordId: this.recordId });
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;

        if (!customer || !customer.email) {
            this.showToast('No customer email', 'The customer has no email address on this Case. Add it before sending.', 'error');
            return;
        }

        const confirmed = await LightningConfirm.open({
            label: 'Send documents to customer',
            message: `DocuSign will email the full loan document pack to ${customer.name || 'the customer'} at ${customer.email} for signing. Continue?`,
            theme: 'warning'
        });
        if (!confirmed) {
            return;
        }

        this.startProcessing();
        try {
            const envelopeId = await sendEnvelopeToCustomerEmail({ recordId: this.recordId });
            if (!envelopeId) {
                throw new Error('The DocuSign envelope could not be sent. Check the System Action logs on the Case.');
            }
            this.envelopeId = envelopeId;
            this.resultLabel = `Sent by email to ${customer.email}`;
            this.stopProcessing();
            this.showToast('Documents sent', `DocuSign has emailed the loan documents to ${customer.email}.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    // ---------- helpers ----------
    get isBusy() {
        return this.loadingSpinner;
    }

    startProcessing() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.resultLabel = null;
        this.startTime = performance.now();
    }

    stopProcessing() {
        this.processingTime = ((performance.now() - this.startTime) / 1000).toFixed(2);
        this.loadingSpinner = false;
    }

    handleError(error) {
        this.loadingSpinner = false;
        const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
        console.error('DocuSign error:', error);
        this.showToast('DocuSign error', message, 'error');
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
