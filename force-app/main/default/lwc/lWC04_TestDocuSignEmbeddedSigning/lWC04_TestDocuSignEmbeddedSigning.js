import { LightningElement, api , track} from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getEmbeddedSigningUrl from '@salesforce/apex/EmbeddedSigningController.getEmbeddedSigningUrl';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';
import LightningConfirm from 'lightning/confirm';
import getCustomerEmailDetails from '@salesforce/apex/EmbeddedSigningController.getCustomerEmailDetails';
import sendEnvelopeToCustomerEmail from '@salesforce/apex/EmbeddedSigningController.sendEnvelopeToCustomerEmail';
import startPackDownload from '@salesforce/apex/EmbeddedSigningController.startPackDownload';
import getPackDownloadStatus from '@salesforce/apex/EmbeddedSigningController.getPackDownloadStatus';

const POLL_INTERVAL_MS = 3000;
const POLL_MAX_ATTEMPTS = 60; // about 3 minutes
 
export default class LWC04_TestDocuSignEmbeddedSigning extends NavigationMixin(LightningElement) {
 

   channel = 'In-App';
   channelPreview = 'Preview';
   @api recordId;   

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    @track resultLabel;
    startTime;

    isConnected = false;
    connectedCallback() {
        this.isConnected = true;
    }

    disconnectedCallback() {
        // stops any pack-download polling when the user leaves the page
        this.isConnected = false;
    }

   handleClick() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.startTime = performance.now(); // Record start time

       sendEnvelope({recordId: this.recordId, channel: this.channel})
           .then((envelopeId) => {
                this.envelopeId = envelopeId;
                return getEmbeddedSigningUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((signingUrl) => {
                // Calculate total time taken
                const endTime = performance.now();
                this.processingTime = ((endTime - this.startTime) / 1000).toFixed(2);
                
                this.loadingSpinner = false;
                window.open(signingUrl, '_blank').focus();
            })
            .catch((error) => {
                this.loadingSpinner = false;
                console.log('Error:');
                console.log(error);
            });
   }
   handlePreviewClick() {
    this.loadingSpinner = true;
    this.envelopeId = null;
    this.processingTime = null;
    this.startTime = performance.now(); // Record start time

   sendEnvelope({recordId: this.recordId, channel: this.channelPreview})
       .then((envelopeId) => {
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
                if(previewWindow) {
                    previewWindow.focus();
                }else {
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
    // ---------- Download Pack (unsigned, with pre-filled values) ----------
    async handleDownloadPack() {
        this.startProcessing();
        this.statusMessage = 'Preparing documents... this can take up to a minute.';
        try {
            const started = await startPackDownload({ recordId: this.recordId });
            this.envelopeId = started.envelopeId;
            this.resultLabel = 'Unsigned loan pack';

            const result = await this.waitForPack(started.jobId);
            this.stopProcessing();
            this.downloadFile(result.contentDocumentId);
            this.showToast('Documents ready', `${result.title} is downloading and has been saved to the Case Files.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    async waitForPack(jobId) {
        for (let attempt = 0; attempt < POLL_MAX_ATTEMPTS; attempt++) {
            if (!this.isConnected) {
                throw new Error('Download stopped because the page was closed. The file will still be saved to the Case Files.');
            }
            // eslint-disable-next-line no-await-in-loop
            await this.wait(POLL_INTERVAL_MS);
            // eslint-disable-next-line no-await-in-loop
            const result = await getPackDownloadStatus({ jobId, recordId: this.recordId });
            if (result.status === 'Ready') {
                return result;
            }
            if (result.status === 'Failed') {
                throw new Error(result.message || 'The documents could not be downloaded.');
            }
        }
        throw new Error('The documents are taking longer than expected. When ready, they will appear in the Case Files.');
    }

    wait(ms) {
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        return new Promise((resolve) => setTimeout(resolve, ms));
    }

    downloadFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__webPage',
            attributes: { url: `/sfc/servlet.shepherd/document/download/${contentDocumentId}` }
        }, false);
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